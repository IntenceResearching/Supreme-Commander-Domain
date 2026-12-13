"""v47: a rebuild waits for the right tier, then cascades one tier at a time.

Field report: a T3 shield (or mex, or anything else) that a T2 engineer could only
restore as T2 was taken by that T2 engineer at once, and the T3 was lost. The
request must instead wait for a T3 engineer for a minute, then allow one tier
lower, then the next one every three minutes, and once the lower tier stands the
mod must order the upgrade back - the request closes only when the building the
domain lost stands on the cell again.
"""
from lupa.lua51 import LuaRuntime
import unittest

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


RECT = """
Create({ Active = true, Polygon = {
    { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
} })
"""

# Jobs of one domain, straight out of the sync snapshot the UI reads.
HELPERS = """
JobCount = function(id)
    local snapshot = GetJobsSnapshot()
    local domain = snapshot.Domains[tostring(id)]
    if domain == nil or domain.Jobs == nil then
        return 0
    end

    local count = 0
    for _ in pairs(domain.Jobs) do
        count = count + 1
    end
    return count
end
"""


class TierCascadeTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_rebuild_waits_for_its_tier_then_cascades_and_upgrades(self):
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            -- A T3 mass extractor: T3 -> T2 -> T1 upgrade chain.
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302", TechCategory = "TECH3" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301", TechCategory = "TECH2" } },
                ueb1301 = { General = { TechCategory = "TECH1" } },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId)
                return blueprintId == "ueb1301" or blueprintId == "ueb1302"
            end
            -- A T3 engineer exists but is busy with an order of its own: the
            -- rebuild waits for it, because it could still come free.
            local t3 = makeJobEngineer({ 18, 0, 18 })
            t3.CanBuild = function(self, blueprintId) return true end
            pushOrder(t3, 9)

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2, t3 }
            RosterTick()   -- baseline snapshot

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()   -- the cell is queued for a rebuild
            assert(JobCount(1) == 1, "a rebuild job is created")

            -- The first minute belongs to an engineer that can build a T3 mex.
            assert(table.getn(buildCalls) == 0, "waits instead of downgrading at once")
            for _ = 1, 11 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 0, "still waiting inside the minute")

            -- A minute gone: one tier lower is allowed, so the T2 engineer builds
            -- the T2 extractor that the chain upgrades from.
            RosterTick()
            RosterTick()
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].BlueprintId == "ueb1302",
                "one tier down, got " .. tostring(buildCalls[1].BlueprintId))
            assert(jobMetrics().CascadeBuilds == 1)
            assert(jobMetrics().TierWaiting == 1)

            -- The foundation appears and finishes: the request is NOT dropped, it
            -- switches to waiting for the upgrade.
            local foundation = makeStructure({ 15, 0, 15 }, { Bp = "ueb1302", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            foundation.Built = false
            RosterTick()

            assert(JobCount(1) == 1, "the request stays open without a T3 engineer")
            assert(table.getn(buildCalls) == 1, "nothing is ordered without a T3 engineer")

            -- The T3 engineer finishes what it was doing: the upgrade back to the
            -- asked-for building is ordered on the same cell, at once.
            t3.Idle = true
            t3.Queue = {}
            RosterTick()

            assert(table.getn(buildCalls) == 2, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[2].BlueprintId == "ueb1303",
                "the upgrade to the requested tier, got " .. tostring(buildCalls[2].BlueprintId))
            assert(buildCalls[2].Unit == t3,
                "given to the engineer that can do it, got " .. tostring(buildCalls[2].Unit == t2 and "the T2 one" or "somebody else"))
            assert(jobMetrics().CascadeUpgrades == 1)

            -- The engine swaps the blueprint in place; the request is satisfied.
            foundation.Blueprint = { BlueprintId = "ueb1303", General = {} }
            ARMYS = ArmyBrains
            ArmyBrains[1].Structures = { foundation }
            RosterTick()

            assert(JobCount(1) == 0, "the request closes when the T3 mex stands there")
            assert(jobMetrics().Completed >= 1)
        """)

    def test_every_tier_lower_costs_three_more_minutes(self):
        """The wait grows by three minutes per tier: 60 s, then 240 s, then 420 s."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301" } },
                ueb1301 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t1 = makeJobEngineer({ 12, 0, 12 })
            t1.CanBuild = function(self, blueprintId) return blueprintId == "ueb1301" end
            -- The army owns a T3 engineer (busy elsewhere), so the wait is real.
            local t3 = makeJobEngineer({ 18, 0, 18 })
            t3.CanBuild = function(self, blueprintId) return true end
            pushOrder(t3, 9)

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t1, t3 }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(JobCount(1) == 1)

            -- One minute in, only one tier down is allowed, and the T1 engineer
            -- builds two tiers down: nothing happens yet.
            for _ = 1, 13 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 0, "the second tier down is still closed")

            -- 60 s + 180 s: the T1 engineer may finally build the T1 extractor.
            for _ = 1, 36 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].BlueprintId == "ueb1301",
                "two tiers down, got " .. tostring(buildCalls[1].BlueprintId))
            assert(jobMetrics().TierWaiting == 2)
        """)

    def test_a_lost_interim_building_is_rebuilt_not_queued_twice(self):
        """One cell keeps one order, even when the lower tier dies."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301" } },
                ueb1301 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId)
                return blueprintId == "ueb1301" or blueprintId == "ueb1302"
            end
            local t3 = makeJobEngineer({ 18, 0, 18 })
            t3.CanBuild = function(self, blueprintId) return true end
            pushOrder(t3, 9)

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2, t3 }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 13 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "the cascade build is ordered")

            local interim = makeStructure({ 15, 0, 15 }, { Bp = "ueb1302", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { interim }
            RosterTick()
            interim.Built = false
            RosterTick()

            -- The T2 the cascade put up is destroyed by the enemy before the T3
            -- can upgrade it.
            interim.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(JobCount(1) == 1, "still one order for the cell, not two")
            local snapshot = GetJobsSnapshot().Domains["1"]
            assert(snapshot.PendingRebuilds == 0,
                "a cell with an open order must not also be queued, got "
                .. tostring(snapshot.PendingRebuilds))
            assert(jobMetrics().CascadeRestarts == 1,
                "cascade restarts: " .. tostring(jobMetrics().CascadeRestarts))
            assert(jobMetrics().Closed == 0, "the request was not dropped")

            -- The same job rebuilds the lower tier at once (its tier is already
            -- allowed) and keeps asking for the T3.
            RosterTick()
            assert(table.getn(buildCalls) == 2, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[2].BlueprintId == "ueb1302",
                "rebuilt at the allowed tier, got " .. tostring(buildCalls[2].BlueprintId))

            local again = makeStructure({ 15, 0, 15 }, { Bp = "ueb1302", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { again }
            RosterTick()
            again.Built = false
            RosterTick()
            assert(JobCount(1) == 1, "back to waiting for the upgrade, request intact")
            t3.Idle = true
            t3.Queue = {}
            RosterTick()
            assert(table.getn(buildCalls) == 3, "the upgrade is ordered once more")
            assert(buildCalls[3].BlueprintId == "ueb1303")
        """)


if __name__ == "__main__":
    unittest.main()
