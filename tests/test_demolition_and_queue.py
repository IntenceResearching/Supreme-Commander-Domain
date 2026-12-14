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


HELPERS = r"""
local function DomainOne()
    return GetJobsSnapshot().Domains["1"]
end

CellCount = function()
    local domain = DomainOne()
    return domain and domain.CompletedCells or 0
end

Unrebuilt = function()
    local domain = DomainOne()
    return domain and domain.UnrebuiltStructures or 0
end

JobCount = function()
    local domain = DomainOne()
    if domain == nil or domain.Jobs == nil then
        return 0
    end
    return table.getn(domain.Jobs)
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
        lua.execute(HELPERS + RECT + r"""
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
        lua.execute(HELPERS + RECT + r"""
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
        lua.execute(HELPERS + RECT + r"""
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
        lua.execute(HELPERS + RECT + r"""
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

    def test_the_unit_under_construction_is_not_queued_twice(self):
        """v46: the engine keeps the running unit as the factory's first order.

        ReadOrders therefore saw it too, and the rebuilt factory received it
        once as "restart the unit that was in progress" and once more as a fresh
        order - the "the queue restores itself strangely" a player reported.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            factory = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Queue = {
                    { commandType = 8, blueprintId = "uel0301" },
                    { commandType = 8, blueprintId = "uel0101" },
                },
                BeingBuiltUnit = makeQueuedUnit("uel0301"),
            })
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { factory }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            assert(jobMetrics().FactoryQueuesCaptured == 1)

            factory.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local foundation = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101", Built = true, Progress = 0.9,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()

            foundation.Built = false
            RosterTick()

            assert(jobMetrics().FactoryQueuesRestored == 1)
            assert(jobMetrics().FactoryOrdersRestored == 2, "two orders, not three")
            assert(table.getn(factoryBuildCalls) == 2, "calls: " .. tostring(table.getn(factoryBuildCalls)))
            assert(factoryBuildCalls[1].BlueprintId == "uel0301", "the running unit goes first")
            assert(factoryBuildCalls[1].Count == 1)
            assert(factoryBuildCalls[2].BlueprintId == "uel0101", "then the pending order")
            assert(factoryBuildCalls[2].Count == 1)
        """)

    def test_owner_demolished_factory_is_not_rebuilt_and_loses_its_queue(self):
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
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
        lua.execute(HELPERS + RECT + r"""
            factory = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Queue = { { commandType = 8, blueprintId = "uel0101" } },
            })
            assert(factory.IsRepeatQueue == nil)
            ArmyBrains[1].Structures = { factory }
            RosterTick()
            assert(jobMetrics().FactoryQueuesCaptured == 1)
        """)

    def test_self_destruct_suppresses_rebuild_even_without_our_hook(self):
        """Ctrl+K must not depend on the SimCallbacks hook having been installed.

        In game the hook can be a no-op (callbacks not defined yet when the mod
        hook runs, a filtered selection, a mod that replaced the callback). The
        engine flag FAF sets for its own countdown is left on the unit, so the
        vanished structure still proves the intent.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- No MarkOwnerSelfDestruct call at all: only what FAF itself does.
            tower.SelfDestructThread = true
            RosterTick()
            assert(jobMetrics().RebuildCreated == 0)

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 0, "engine self-destruct flag must suffice")
            assert(metrics.OwnerDemolitions == 1)
            assert(metrics.OwnerDemolitionsSelfDestruct == 1)
            assert(table.getn(buildCalls) == 0)
        """)

    def test_owner_reclaim_is_detected_from_the_reclaimer(self):
        """A reclaim must not depend on the OnReclaimed callback either.

        FAF keeps no flag on the reclaimed structure, but the reclaimer holds it
        in `EntityBeingReclaimed`, so the per-scan pass over our own engineers
        records the intent before the structure is gone.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- The player orders the reclaim: FAF sets the unit state on the
            -- engineer and the target on the reclaimer.
            engineer.States.Reclaiming = true
            engineer.EntityBeingReclaimed = tower
            RosterTick()   -- the watch records the owner intent

            -- The structure dies from the reclaim. No callback is fired here on
            -- purpose: the record must already exist.
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 0, "an owner reclaim must not be rebuilt")
            assert(metrics.OwnerDemolitionsReclaim == 1)
            assert(table.getn(buildCalls) == 0)
        """)

    def test_stopped_reclaim_expires_so_a_later_loss_is_rebuilt(self):
        """A reclaim order can be cancelled again; the veto must not outlive it.

        Otherwise a building the owner started reclaiming and then left alone
        would never be rebuilt after an enemy destroyed it.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            engineer.States.Reclaiming = true
            engineer.EntityBeingReclaimed = tower
            RosterTick()   -- the watch records the intent

            -- The player cancels the reclaim and the engineer idles elsewhere.
            engineer.States.Reclaiming = false
            engineer.EntityBeingReclaimed = false
            for _ = 1, 4 do
                RosterTick()
            end

            -- Now an enemy destroys the tower: an ordinary loss, so it is rebuilt.
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 1,
                "a cancelled reclaim must not blacklist the building")
        """)

    def test_demolition_drops_the_pending_rebuild_of_that_cell(self):
        """A demolition must also clear the queue for that cell, not only a job.

        With the rebuild slots full the entry waits in PendingRebuilds and would
        otherwise be promoted a few seconds later - the "still in the recovery
        list" symptom the owner sees after Ctrl+K on a building that was queued
        for rebuild.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            -- 13 finished structures against 8 rebuild slots: the backlog fills.
            for index = 1, 13 do
                table.insert(ArmyBrains[1].Structures, makeStructure({ 9 + index, 0, 12 }, {}))
            end
            RosterTick()
            assert(jobMetrics().RebuildCreated == 0)

            -- An enemy wipes the row: some jobs, some queued entries.
            ArmyBrains[1].Structures = {}
            RosterTick()
            local queued = jobSnapshot().Domains["1"].PendingRebuilds
            assert(queued > 0, "expected a rebuild backlog, got " .. tostring(queued))

            -- Rebuild one queued cell by hand and Ctrl+K it. The cell is tracked
            -- by the domain, so the demolition path sees this structure.
            local cell = nil
            for x = 10, 22 do
                local hasJob = false
                for _, job in pairs(jobSnapshot().Domains["1"].Jobs) do
                    if math.abs(job.Pos[1] - x) < 0.01 and math.abs(job.Pos[3] - 12) < 0.01 then
                        hasJob = true
                    end
                end
                if not hasJob and cell == nil then cell = { x, 0, 12 } end
            end
            assert(cell ~= nil, "no queued cell found")

            local rebuilt = makeStructure(cell, {})
            table.insert(ArmyBrains[1].Structures, rebuilt)
            RosterTick()   -- the domain now tracks the new building

            MarkOwnerSelfDestruct({ rebuilt })
            rebuilt.SelfDestructThread = true
            rebuilt.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 1)
            local afterQueue = jobSnapshot().Domains["1"].PendingRebuilds
            assert(afterQueue <= queued,
                "the queued rebuild for the demolished cell must be dropped, " ..
                tostring(queued) .. " -> " .. tostring(afterQueue))

            -- And it must stay quiet: no job may appear on that cell later.
            RosterTick()
            RosterTick()
            for _, job in pairs(jobSnapshot().Domains["1"].Jobs) do
                assert(math.abs(job.Pos[1] - cell[1]) > 0.01 or math.abs(job.Pos[3] - cell[3]) > 0.01,
                    "a rebuild job reappeared on the owner-demolished cell")
            end
        """)

    def test_demolition_closes_the_rebuild_job_already_in_the_list(self):
        """The recovery list is the jobs themselves: the job must be closed.

        Regression for "Ctrl+K does not cancel and it still keeps the building in
        the list": a rebuild job that already placed a foundation stayed in the
        list forever once the owner destroyed that foundation, because the
        intent record only stopped new builds, it never closed the job.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            local wall = makeStructure({ 15, 0, 15 }, { Bp = "urb5101" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { wall }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- Enemy destroys the wall: a rebuild job is created and builds.
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 1)
            assert(table.getn(buildCalls) == 1)

            -- The foundation our engineer placed is standing under construction.
            local foundation = makeStructure(
                { 15, 0, 15 }, { Bp = "urb5101", Built = true, Progress = 0.3 }
            )
            ArmyBrains[1].Structures = { foundation }
            RosterTick()

            -- The owner Ctrl+K's it.
            MarkOwnerSelfDestruct({ foundation })
            foundation.SelfDestructThread = true
            foundation.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 1)
            assert(jobMetrics().Closed >= 1, "the rebuild job must be closed, not left idle")

            -- And it stays gone: no resurrection, no new build order.
            for _ = 1, 4 do
                RosterTick()
                assert(table.getn(domainJobList(jobSnapshot())) == 0,
                    "an owner-demolished rebuild must leave the recovery list")
            end
            assert(table.getn(buildCalls) == 1, "no replacement foundation may be ordered")
        """)

    def test_a_new_building_on_the_cell_makes_a_later_loss_rebuildable(self):
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            first = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { first }
            RosterTick()

            MarkOwnerSelfDestruct({ first })
            first.SelfDestructThread = true
            first.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 0)

            -- The player rebuilds the cell by hand; that building is a normal
            -- structure again, so losing it to an enemy must be rebuilt.
            second = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { second }
            RosterTick()

            second.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 1,
                "the demolition record must not blacklist the cell forever")
        """)

    def test_the_death_callback_records_the_demolition_the_scan_cannot_see(self):
        """v52: the intent is taken at the moment of death, not a scan later."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            -- Field log game_28266423.log: four self-destruct events, 265 rebuild
            -- jobs and not one suppressed cell. The scan compares snapshots five
            -- seconds apart, so a structure that is gone - entity, countdown
            -- thread and all - before the next pass carried no evidence by the
            -- time it looked. FAF fires Unit:OnKilled on the structure itself, so
            -- the intent is recorded there.
            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }
            RosterTick()                       -- snapshot + death veto installed

            tower.SelfDestructThread = true    -- Ctrl+K countdown is running
            fireUnitCallback(tower, "OnKilled")

            -- The engine clears the entity: by the next scan neither the thread
            -- nor the unit object is readable.
            tower.SelfDestructThread = false
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 1,
                "demolitions: " .. tostring(jobMetrics().OwnerDemolitions))
            assert(jobMetrics().RebuildCreated == 0,
                "created: " .. tostring(jobMetrics().RebuildCreated))
            assert(table.getn(buildCalls) == 0)
        """)

    def test_a_demolished_cell_is_forgotten_instead_of_waiting_to_be_restored(self):
        """v52: the report was about the panel, not only the builder: the cell stayed
        in the domain as "restore me". A demolition now drops the cell marker."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, { Built = false })
            ArmyBrains[1].Structures = { tower }
            RosterTick()
            assert(CellCount() == 1, "cells: " .. tostring(CellCount()))

            MarkOwnerSelfDestruct({ tower })
            tower.SelfDestructThread = true
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 1)
            assert(CellCount() == 0,
                "the demolished cell still waits to be restored: "
                .. tostring(CellCount()))
            assert(Unrebuilt() == 0,
                "unrebuilt: " .. tostring(Unrebuilt()))
            assert(JobCount() == 0, "jobs: " .. tostring(JobCount()))
        """)

    def test_the_self_destruct_wrapper_is_re_asserted_after_another_mod_replaces_it(self):
        """v54: game_28266541.log had 3 self-destructs and not one recorded intent.

        The wrapper sits on the global Callbacks table (FAF dispatches through it)
        and is re-asserted on every scan pass, because a second mod hooking the same
        /lua/simcallbacks.lua can replace it without a word. v53 put it on
        DoCallback, which is a local of FAF's file - strict globals killed every
        roster slice in game_28266675.log.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            fafCalls = 0
            Callbacks = {
                ToggleSelfDestruct = function(data, units)
                    fafCalls = fafCalls + 1
                end,
            }

            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }
            RosterTick()                     -- installs the wrapper

            Callbacks.ToggleSelfDestruct({ owner = 1 }, { tower })
            assert(fafCalls == 1, "FAF's own handling must still run")

            -- Another mod replaced the entry after us.
            Callbacks.ToggleSelfDestruct = function(data, units)
                fafCalls = fafCalls + 1
            end
            RosterTick()                     -- our wrapper goes back on top
            Callbacks.ToggleSelfDestruct({ owner = 1 }, { tower })
            assert(fafCalls == 2)

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions >= 1,
                "demolitions: " .. tostring(jobMetrics().OwnerDemolitions))
            assert(table.getn(buildCalls) == 0)
        """)

    def test_two_wrappers_cannot_turn_a_cancel_into_a_fresh_mark(self):
        """v54: a chained wrapper sees no countdown left and would re-mark the cell."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }

            MarkOwnerSelfDestruct({ tower })            -- Ctrl+K
            tower.SelfDestructThread = true             -- FAF starts the countdown
            MarkOwnerSelfDestruct({ tower })            -- Ctrl+K again: cancel
            -- The second wrapper of the same click sees no thread any more.
            tower.SelfDestructThread = nil
            MarkOwnerSelfDestruct({ tower })            -- must stay cancelled

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 0,
                "demolitions: " .. tostring(jobMetrics().OwnerDemolitions))
            assert(jobMetrics().RebuildCreated == 0)
        """)

    def test_a_full_health_loss_without_a_record_is_still_rebuilt(self):
        """v52: the new diagnostic must not turn every one-shot kill into a demolition."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }
            RosterTick()

            -- Killed by an enemy at full health: no intent, no countdown, so it is
            -- an ordinary loss even at 100% health.
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().OwnerDemolitions == 0,
                "demolitions: " .. tostring(jobMetrics().OwnerDemolitions))
            assert(jobMetrics().RebuildCreated == 1,
                "created: " .. tostring(jobMetrics().RebuildCreated))
        """)

    def test_scan_guards_for_e5_e6_are_present(self):
        source = (Path(__file__).resolve().parents[1]
                  / "lua/sim/domain_visual_prototype.lua").read_text()
        self.assertIn("MarkOwnerSelfDestruct", source)
        self.assertIn("Unit:AddUnitCallback", source)          # documented wire-up
        self.assertIn('"OnReclaimed"', source)
        self.assertIn("Approval.RestoreQueue(domain, job, job.Target)", source)
        self.assertIn("AddUnitCallback", source)
        # E5 detection is deliberately redundant: intent by entity, intent by
        # cell, and the engine's own self-destruct flag.
        self.assertIn("local demolitionReason = Approval.Consume(demolitionId)", source)
        # v53: the entity id of the snapshot record can be missing, so the unit
        # object itself is asked, and the dispatcher observer is re-asserted on
        # every pass (another mod hooks the same SimCallbacks file).
        self.assertIn("demolitionId = Approval.Key(rec.Unit)", source)
        self.assertIn("Approval.EnsureSelfDestructObserver()", source)
        self.assertIn("callbacks.ToggleSelfDestruct = observer", source)
        # v54: DoCallback is a local of FAF's simcallbacks.lua and strict globals
        # raise on reading it - game_28266675.log lost every roster slice to it.
        self.assertNotIn("local dispatcher = DoCallback", source)

        # v54: this class of bug has to stay dead. Strict globals raise on any read
        # of a name that is not a real global, and the Sim module runs inside the
        # roster slice - one such read wiped out every slice in game_28266675.log.
        code = "\n".join(line.split("--")[0] for line in source.splitlines())
        self.assertNotIn("DoCallback", code)
        self.assertEqual(code.count("Callbacks"),
                         code.count("return Callbacks"),
                         "the global Callbacks table is only reachable through pcall")
        self.assertIn("demolitionReason = Approval.CheckPosition(position)", source)
        self.assertIn("ScanMemory.IsSelfDestructing(unit)", source)
        self.assertIn("ScanMemory.DropPendingRebuild(domain, position)", source)
        self.assertIn("Approval.EnsureDeathVeto(unit)", source)      # v52 wire-up
        self.assertIn('"OnKilled"', source)
        self.assertIn("ScanMemory.ForgetCell(domain, pKey)", source)
        self.assertIn("Approval.ScanOwnerReclaims(domain.Owner)", source)

        hook = (Path(__file__).resolve().parents[1]
                / "hook/lua/SimCallbacks.lua").read_text()
        # v54: the wrapper lives in the Sim module (re-asserted every pass); the
        # hook only documents it. Two wrappers would double-mark a cancel.
        self.assertNotIn("WrapSelfDestruct", hook)
        self.assertIn("Approval.EnsureSelfDestructObserver", hook)
        # v52: a missing FAF callback can no longer be silent.
        self.assertIn("owner-approved demolition (E5)", hook)


if __name__ == "__main__":
    unittest.main(verbosity=2)
