"""v47: a rebuild waits for the right tier, then cascades and upgrades back.

Field report: a T3 shield (or mex, or anything else) that a T2 engineer could only
restore as T2 was taken by that T2 engineer at once, and the T3 was lost. The
request must instead wait for the right engineer for two minutes (a busy engineer
of the right tier is worth waiting for), then allow one tier lower, then the next
one every three minutes; once the lower tier stands the mod orders the upgrade
back, one rung at a time, and the request closes only when the building the domain
lost stands on the cell again.

Blueprint chains are one-directional data: T3 -> T2 -> T1, where T2 and T3 exist
only as in-place upgrades. A cell can therefore only take the base of the chain,
and the climb back is a sequence of upgrade orders (a T3 HQ is never ordered onto
a T1 HQ), while a support factory - buildable directly when the army has the tech -
has no chain at all and is never replaced by a lower tier.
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

JobField = function(id, field)
    local snapshot = GetJobsSnapshot()
    local domain = snapshot.Domains[tostring(id)]
    if domain == nil or domain.Jobs == nil then
        return nil
    end

    for _, job in pairs(domain.Jobs) do
        return job[field]
    end
    return nil
end

PendingCount = function(id)
    local snapshot = GetJobsSnapshot()
    local domain = snapshot.Domains[tostring(id)]
    return domain and domain.PendingRebuilds or 0
end
"""


class TierCascadeTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_rebuild_waits_two_minutes_for_its_tier_then_climbs_back(self):
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            -- A T3 mass extractor: T3 -> T2 -> T1, both upper tiers upgrade-only.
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

            assert(table.getn(buildCalls) == 0, "waits instead of downgrading at once")
            for _ = 1, 23 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 0, "still waiting inside the two minutes")
            assert(JobField(1, "TierSkip") == 0, "the exact tier is still the only one")

            -- Two minutes gone: one tier is let through, but the T2 engineer can
            -- only place the base of the chain (a T2 mex is an upgrade, not a
            -- foundation), so two tiers down it is - after the second wait.
            for _ = 1, 40 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].BlueprintId == "ueb1301",
                "the base of the chain, got " .. tostring(buildCalls[1].BlueprintId))
            assert(jobMetrics().CascadeBuilds == 1)
            assert(jobMetrics().TierWaiting == 2)

            -- The foundation appears and finishes: the request stays open and the
            -- climb back starts, one rung at a time.
            local interim = makeStructure({ 15, 0, 15 }, { Bp = "ueb1301", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { interim }
            RosterTick()
            interim.Built = false
            interim.Idle = true
            RosterTick()
            t2.Idle = true
            t2.Queue = {}
            RosterTick()

            -- v52: the rung is an in-place upgrade of the building, ordered on
            -- the building itself - no engineer is sent at all.
            assert(table.getn(buildCalls) == 1,
                "the foundation stays the only build order, calls: "
                .. tostring(table.getn(buildCalls)))
            assert(table.getn(upgradeCalls) == 1,
                "upgrades: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[1].BlueprintId == "ueb1302",
                "one rung up, got " .. tostring(upgradeCalls[1].BlueprintId))
            assert(upgradeCalls[1].Unit == interim, "the building upgrades itself")
            assert(jobMetrics().CascadeUpgrades == 1)

            -- The T2 mex stands: the last rung goes on the same building without
            -- waiting for any engineer. That wait is what the field log showed -
            -- "waiting to upgrade it to ueb1303" and then silence for ever.
            interim.Blueprint = {
                BlueprintId = "ueb1302", General = { UpgradesFrom = "ueb1301" },
            }
            interim.Built = false
            interim.Idle = true
            RosterTick()
            assert(table.getn(upgradeCalls) == 2,
                "upgrades: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[2].BlueprintId == "ueb1303",
                "the asked-for tier, got " .. tostring(upgradeCalls[2].BlueprintId))
            assert(upgradeCalls[2].Unit == interim,
                "the T2 building climbs to T3 by itself")
            assert(t2.Idle == true or table.getn(t2.Queue) == 1,
                "the engineers are not needed for the upgrade")
            assert(JobCount(1) == 1, "the request stays open until the T3 stands")

            interim.Blueprint = {
                BlueprintId = "ueb1303", General = { UpgradesFrom = "ueb1302" },
            }
            interim.Built = false
            RosterTick()
            assert(JobCount(1) == 0, "the request closes when the T3 mex stands there")
            assert(jobMetrics().Completed >= 1)
        """)

    def test_every_tier_lower_costs_three_more_minutes(self):
        """The wait grows by three minutes per tier: 120 s, then 300 s."""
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

            -- Two minutes in, one tier down is allowed and nothing more.
            for _ = 1, 25 do
                RosterTick()
            end
            assert(JobField(1, "TierSkip") == 1,
                "skip " .. tostring(JobField(1, "TierSkip")))
            assert(table.getn(buildCalls) == 0, "the second tier down is still closed")

            -- 120 s + 180 s: the base of the chain may finally be built.
            for _ = 1, 36 do
                RosterTick()
            end
            assert(JobField(1, "TierSkip") == 2)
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
            for _ = 1, 60 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "the cascade build is ordered: "
                .. tostring(table.getn(buildCalls)))

            local interim = makeStructure({ 15, 0, 15 }, { Bp = "ueb1301", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { interim }
            RosterTick()
            interim.Built = false
            RosterTick()

            -- The base the cascade put up is destroyed before the climb back.
            interim.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(JobCount(1) == 1, "still one order for the cell, not two")
            assert(PendingCount(1) == 0, "a cell with an open order is not queued as well")
            assert(jobMetrics().CascadeRestarts == 1,
                "restarts: " .. tostring(jobMetrics().CascadeRestarts))
            assert(jobMetrics().Closed == 0, "the request was not dropped")

            -- The same job rebuilds the base at once (its tier is already allowed)
            -- and keeps asking for the T3.
            t2.Idle = true
            t2.Queue = {}
            RosterTick()
            local calls = table.getn(buildCalls)
            assert(calls >= 2, "the base is ordered again, calls: " .. tostring(calls))
            assert(buildCalls[calls].BlueprintId == "ueb1301",
                "rebuilt at the allowed tier, got " .. tostring(buildCalls[calls].BlueprintId))
            assert(JobCount(1) == 1, "still one order after the restart")
            assert(JobField(1, "TierUpBp") == "ueb1303", "the request is still the T3")
        """)

    def test_a_command_centre_climbs_its_chain_one_step_at_a_time(self):
        """A T3 HQ cannot be ordered where a T1 HQ stands: T2 comes first."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb0301 = { General = { UpgradesFrom = "ueb0201" }, Categories = { "FACTORY" } },
                ueb0201 = { General = { UpgradesFrom = "ueb0101" }, Categories = { "FACTORY" } },
                ueb0101 = { General = {}, Categories = { "FACTORY" } },
            }

            local hq = makeStructure({ 15, 0, 15 }, { Bp = "ueb0301" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId)
                return blueprintId == "ueb0101" or blueprintId == "ueb0201"
            end

            ArmyBrains[1].Structures = { hq }
            ArmyBrains[1].Engineers = { t2 }
            RosterTick()

            hq.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            -- No engineer can build a T3 HQ at all, so there is nothing to wait
            -- for: the base of the chain goes up at once - and the base is the T1
            -- HQ, never "a T2 HQ from scratch".
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].BlueprintId == "ueb0101",
                "the base first, got " .. tostring(buildCalls[1].BlueprintId))

            local base = makeStructure({ 15, 0, 15 }, { Bp = "ueb0101", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { base }
            RosterTick()
            base.Built = false
            base.GetCommandQueue = function(self) return self.Queue or {} end
            base.Queue = {}
            t2.Idle = true
            t2.Queue = {}
            RosterTick()
            RosterTick()

            -- One rung: the T2 HQ, ordered on the HQ itself.
            local upgrades = table.getn(upgradeCalls)
            assert(upgrades == 1, "upgrades: " .. tostring(upgrades))
            assert(upgradeCalls[upgrades].BlueprintId == "ueb0201",
                "one step at a time, got " .. tostring(upgradeCalls[upgrades].BlueprintId))
            assert(upgradeCalls[upgrades].Unit == base, "the HQ upgrades itself")
            assert(table.getn(buildCalls) == 1, "no engineer is sent for a rung")
            assert(jobMetrics().CascadeUpgrades == 1)

            -- The T2 HQ stands; the last rung is ordered on it directly. No T3
            -- engineer is waited for: the engine does the upgrade on the building.
            base.Blueprint = {
                BlueprintId = "ueb0201", General = { UpgradesFrom = "ueb0101" },
                Categories = { "FACTORY" },
            }
            base.Built = false
            t2.Idle = true
            t2.Queue = {}
            for _ = 1, 3 do
                RosterTick()
            end

            upgrades = table.getn(upgradeCalls)
            assert(upgrades == 2, "upgrades: " .. tostring(upgrades))
            assert(upgradeCalls[upgrades].BlueprintId == "ueb0301",
                "the last rung, got " .. tostring(upgradeCalls[upgrades].BlueprintId))
            assert(table.getn(buildCalls) == 1,
                "an upgrade never turns into a build order, calls: "
                .. tostring(table.getn(buildCalls)))

            base.Blueprint = {
                BlueprintId = "ueb0301", General = { UpgradesFrom = "ueb0201" },
                Categories = { "FACTORY" },
            }
            base.Built = false
            RosterTick()
            assert(JobCount(1) == 0, "the request closes on the T3 HQ")
        """)

    def test_a_running_upgrade_is_not_ordered_again(self):
        """v52: the rung is ordered once; while it builds, the retry budget waits."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301" } },
                ueb1301 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId) return blueprintId == "ueb1301" end

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2 }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 60 do
                RosterTick()
            end

            local interim = makeStructure({ 15, 0, 15 }, { Bp = "ueb1301", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { interim }
            RosterTick()
            interim.Built = false
            interim.Idle = true
            RosterTick()
            t2.Idle = true
            t2.Queue = {}
            RosterTick()

            assert(table.getn(upgradeCalls) == 1, "first rung")
            local unit = upgradeCalls[1].Unit
            assert(unit == interim)
            assert(unit.Built == true, "the mock engine starts the upgrade")

            -- Ten scans later the upgrade is still running: no second order may be
            -- sent, and the attempts must not be burnt either.
            for _ = 1, 10 do
                RosterTick()
            end
            assert(table.getn(upgradeCalls) == 1,
                "the same rung was ordered again: " .. tostring(table.getn(upgradeCalls)))
            assert(JobField(1, "TierPhase") == "upgrade", "still waiting for the rung")

            -- The upgrade finishes: the chain moves on by itself.
            interim.Built = false
            interim.Work = 1
            interim.Blueprint = {
                BlueprintId = "ueb1302", General = { UpgradesFrom = "ueb1301" },
            }
            RosterTick()
            assert(table.getn(upgradeCalls) == 2,
                "the next rung: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[2].BlueprintId == "ueb1303",
                "got " .. tostring(upgradeCalls[2].BlueprintId))
        """)

    def test_an_upgrade_that_replaces_the_unit_is_followed_not_rebuilt(self):
        """v53: a field log had one cell take 258 build orders.

        An in-place upgrade replaces the unit: the job target dies exactly when the
        chain took a step, and the old code called that "the interim building is
        lost" and ordered the base tier again onto a cell that was already occupied.
        The engine ignores such an order silently, so the loop ran for the whole
        match. The structure standing on the cell must become the new target.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301" } },
                ueb1301 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId) return blueprintId == "ueb1301" end

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2 }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 60 do
                RosterTick()
            end

            local interim = makeStructure({ 15, 0, 15 }, { Bp = "ueb1301", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { interim }
            RosterTick()
            interim.Built = false
            interim.Idle = true
            RosterTick()
            t2.Idle = true
            t2.Queue = {}
            RosterTick()

            assert(table.getn(upgradeCalls) == 1, "the first rung is ordered")
            assert(table.getn(buildCalls) == 1, "one foundation order, calls: "
                .. tostring(table.getn(buildCalls)))

            -- The engine performs the upgrade: the old unit is gone and a new unit
            -- of the next tier stands on the same cell.
            interim.Dead = true
            local upgraded = makeStructure({ 15, 0, 15 }, { Bp = "ueb1302", Built = false })
            ArmyBrains[1].Structures = { upgraded }

            RosterTick()   -- adoption: the standing structure becomes the target
            RosterTick()   -- and the chain continues from it

            assert(table.getn(buildCalls) == 1,
                "no build order may be sent onto the occupied cell, calls: "
                .. tostring(table.getn(buildCalls)))
            assert(table.getn(upgradeCalls) == 2,
                "upgrades: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[2].Unit == upgraded,
                "the new unit is the one that climbs further")
            assert(upgradeCalls[2].BlueprintId == "ueb1303",
                "got " .. tostring(upgradeCalls[2].BlueprintId))
            assert(JobCount(1) == 1, "one request for the cell, not two")
        """)

    def test_no_build_order_is_sent_onto_an_occupied_cell(self):
        """v53: the request storm was a build order the engine silently ignores."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1303 = { General = { UpgradesFrom = "ueb1302" } },
                ueb1302 = { General = { UpgradesFrom = "ueb1301" } },
                ueb1301 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1303" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId) return blueprintId == "ueb1301" end

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2 }
            RosterTick()

            mex.Dead = true
            -- Something the mod never tracked already stands where the rebuild was
            -- requested (exactly the upgraded interim of the field log).
            local squatter = makeStructure({ 15, 0, 15 }, { Bp = "ueb1302", Built = false })
            ArmyBrains[1].Structures = { squatter }

            for _ = 1, 20 do
                RosterTick()
            end

            assert(table.getn(buildCalls) == 0,
                "the occupied cell took a build order, calls: "
                .. tostring(table.getn(buildCalls)))
            -- The standing structure is taken over (as a target or as an adopted
            -- rebuild) and the cell keeps exactly one request.
            assert(JobCount(1) <= 1, "jobs: " .. tostring(JobCount(1)))
        """)

    def test_an_upgrade_only_rung_is_climbed_even_when_the_build_menu_says_no(self):
        """v55: game_2826667x.log — the T3 mex stayed a T1 forever.

        Mass extractors, radars and shields are upgrade-only blueprints: they never
        appear in an engineer's build menu, so `structure:CanBuild` answers no to
        every one of them. The v53 gate took that as "wait for tech" and the post-
        rebuild climb never started. The blueprint chain is the authority instead.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1103 = { General = { UpgradesFrom = "ueb1102" } },
                ueb1102 = { General = { UpgradesFrom = "ueb1101" } },
                ueb1101 = { General = {} },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1103" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            engineer.CanBuild = function(self, blueprintId) return blueprintId == "ueb1101" end

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- A T3 mex cannot be placed on an empty cell: the rebuild puts T1 there.
            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 60 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))

            local t1 = makeStructure({ 15, 0, 15 }, { Bp = "ueb1101", Built = true, Progress = 0.4 })
            -- The engine's build menu of a mex refuses both upgrade-only rungs.
            t1.CanBuild = function(self, blueprintId) return false end
            ArmyBrains[1].Structures = { t1 }
            RosterTick()
            t1.Built = false
            t1.Idle = true
            engineer.Idle = true
            engineer.Queue = {}

            for _ = 1, 14 do
                RosterTick()
            end

            assert(table.getn(upgradeCalls) >= 1,
                "the chain must be climbed: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[1].BlueprintId == "ueb1102",
                "one rung at a time, got " .. tostring(upgradeCalls[1].BlueprintId))
        """)

    def test_a_mex_chain_that_only_knows_its_base_climbs_one_tier_at_a_time(self):
        """v56: mex T2/T3 reach the base through UpgradesFromBase, not a chain.

        Read as "the next rung", a T1 mex is then asked to become a T3 mex in one
        go - an upgrade the engine silently ignores. The engine itself is asked
        which rung is legal: `Unit:CanBuild` names the T2 mex, so the T2 mex is
        what gets ordered.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1103 = { General = { UpgradesFromBase = "ueb1101" } },
                ueb1102 = { General = { UpgradesFromBase = "ueb1101" } },
                -- The forward pointer is the only data that names the next tier.
                ueb1101 = { General = { UpgradesTo = "ueb1102" } },
            }

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1103" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            engineer.Buildables = { ueb1101 = true }

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 20 do
                RosterTick()
            end

            local t1 = makeStructure({ 15, 0, 15 }, { Bp = "ueb1101", Built = true, Progress = 0.4 })
            -- The engine's build menu of a mex: only the next tier is legal.
            t1.CanBuild = function(self, blueprintId) return blueprintId == "ueb1102" end
            ArmyBrains[1].Structures = { t1 }
            RosterTick()
            t1.Built = false
            t1.Idle = true
            engineer.Idle = true
            engineer.Queue = {}

            for _ = 1, 14 do
                RosterTick()
            end

            assert(table.getn(upgradeCalls) >= 1,
                "the mex must climb: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[1].BlueprintId == "ueb1102",
                "the rung the engine named, got " .. tostring(upgradeCalls[1].BlueprintId))
        """)

    def test_a_rung_the_engine_ignored_is_replaced_by_another(self):
        """v56: a refused upgrade throws nothing - it is simply ignored.

        The mod therefore watches the blueprint after ordering: if it did not move
        and nothing is under construction, that rung is remembered as tried and the
        next pass picks another one.
        """
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1103 = { General = { UpgradesFrom = "ueb1102" } },
                ueb1102 = { General = { UpgradesFrom = "ueb1101" } },
                ueb1101 = { General = {} },
            }

            -- The engine takes the T2 rung and quietly ignores anything else.
            IssueUpgrade = function(units, blueprintId)
                local unit = units[1]
                table.insert(upgradeCalls, { Unit = unit, BlueprintId = blueprintId })
                if blueprintId ~= "ueb1102" then
                    return nil
                end
                unit.Built = true
                unit.Work = 0
                return { commandType = 20, blueprintId = blueprintId }
            end

            local mex = makeStructure({ 15, 0, 15 }, { Bp = "ueb1103" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            engineer.Buildables = { ueb1101 = true }
            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 20 do
                RosterTick()
            end

            local t1 = makeStructure({ 15, 0, 15 }, { Bp = "ueb1101", Built = true, Progress = 0.4 })
            t1.CanBuild = function(self, blueprintId) return blueprintId == "ueb1103" end
            ArmyBrains[1].Structures = { t1 }
            RosterTick()
            t1.Built = false
            t1.Idle = true
            engineer.Idle = true
            engineer.Queue = {}

            for _ = 1, 24 do
                RosterTick()
            end

            assert(table.getn(upgradeCalls) >= 2,
                "calls: " .. tostring(table.getn(upgradeCalls)))
            assert(upgradeCalls[1].BlueprintId == "ueb1103",
                "first the rung the menu claimed: " .. tostring(upgradeCalls[1].BlueprintId))
            assert(upgradeCalls[2].BlueprintId == "ueb1102",
                "then the one the engine takes: " .. tostring(upgradeCalls[2].BlueprintId))
            assert((jobMetrics().CascadeSilentRefusals or 0) >= 1,
                "refusals: " .. tostring(jobMetrics().CascadeSilentRefusals))
        """)

    def test_an_upgrade_never_crosses_a_faction(self):
        """v59: game_28266928.log had urb0102 -> zrb9502 refused six times."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                urb1102 = { General = { FactionName = "Cybran",
                                        UpgradesFrom = "urb1101" } },
                urb1101 = { General = { FactionName = "Cybran" } },
                zrb9502 = { General = { FactionName = "Seraphim" } },
            }

            local structure = {
                BlueprintId = "urb1101",
                GetBlueprint = function(self)
                    return { BlueprintId = self.BlueprintId, General = {} }
                end,
                CanBuild = function(self, other) return true end,
            }

            local ok, why = GetUpgradeVerdict(structure, "urb1101", "urb1102")
            assert(ok == true and why == "chain", tostring(ok) .. "/" .. tostring(why))

            ok, why = GetUpgradeVerdict(structure, "urb1101", "zrb9502")
            assert(ok == false and why == "faction", tostring(ok) .. "/" .. tostring(why))
        """)

    def test_a_mobile_unit_on_the_cell_is_not_adopted_as_the_next_rung(self):
        """v59: the engine was asked to turn a Cybran engineer into a structure."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                zrb9502 = { General = { FactionName = "Seraphim" } },
                urb0102 = { General = { FactionName = "Cybran" } },
            }

            local tower = makeStructure({ 15, 0, 15 }, { Bp = "zrb9502" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- The tower is lost; a mobile unit happens to stand on the cell.
            local walker = makeStructure({ 15, 0, 15 }, { Bp = "urb0102" })
            walker.Blueprint = { BlueprintId = "urb0102", CategoriesHash = { ENGINEER = true },
                                 Categories = { "ENGINEER" } }
            tower.Dead = true
            ArmyBrains[1].Structures = { walker }
            for _ = 1, 6 do
                RosterTick()
            end

            assert(table.getn(upgradeCalls) == 0,
                "no upgrade may be ordered on a mobile unit: "
                    .. tostring(table.getn(upgradeCalls)))
        """)

    def test_the_upgrade_rule_names_every_legal_answer_and_no_other(self):
        """v55: chain first, then the engine's hint, then the build menu."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb1103 = { General = { UpgradesFrom = "ueb1102" } },
                ueb1102 = { General = { UpgradesFrom = "ueb1101" } },
                ueb1101 = { General = {} },
                zeb9501 = { General = {} },
            }

            local function structure(bp, canBuild, upgradesTo)
                return {
                    BlueprintId = bp,
                    UpgradesTo = upgradesTo,
                    GetBlueprint = function(self)
                        return { BlueprintId = self.BlueprintId, General = {} }
                    end,
                    CanBuild = function(self, other) return canBuild end,
                }
            end

            -- 1) the blueprint chain: a mex climbs to the next rung although its
            --    build menu refuses every upgrade-only blueprint.
            local ok, why = GetUpgradeVerdict(structure("ueb1101", false), "ueb1101", "ueb1102")
            assert(ok == true and why == "chain", tostring(ok) .. "/" .. tostring(why))

            -- 2) the engine's own next-upgrade hint.
            ok, why = GetUpgradeVerdict(structure("ueb0303", false, "ueb0303"), "ueb0101", "ueb0303")
            assert(ok == true and why == "engine", tostring(ok) .. "/" .. tostring(why))

            -- 3) the build menu, for rungs with no chain at all.
            ok, why = GetUpgradeVerdict(structure("ueb0101", true), "ueb0101", "ueb0303")
            assert(ok == true and why == "canbuild", tostring(ok) .. "/" .. tostring(why))

            -- 4) a rung nothing explains is refused - this is what keeps a building
            --    from drifting into another faction's blueprint.
            ok, why = GetUpgradeVerdict(structure("zeb9501", false), "zeb9501", "ueb1102")
            assert(ok == false and why == "tech", tostring(ok) .. "/" .. tostring(why))

            -- 5) and a building is never "upgraded" into what it already is.
            ok, why = GetUpgradeVerdict(structure("ueb1101", true), "ueb1101", "ueb1101")
            assert(ok == false and why == "already", tostring(ok) .. "/" .. tostring(why))
        """)

    def test_a_support_factory_is_never_replaced_by_a_lower_tier(self):
        """A support factory has no upgrade chain: a lower tier cannot be bridged."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            -- Support factories are built directly when the army has the tech, so
            -- there is no UpgradesFrom chain to climb back through.
            __blueprints = {
                ueb0303 = { General = {}, Categories = { "FACTORY" } },
                ueb0101 = { General = {}, Categories = { "FACTORY" } },
            }

            local support = makeStructure({ 15, 0, 15 }, { Bp = "ueb0303" })
            local t1 = makeJobEngineer({ 12, 0, 12 })
            t1.CanBuild = function(self, blueprintId) return blueprintId == "ueb0101" end
            local t3 = makeJobEngineer({ 18, 0, 18 })
            t3.CanBuild = function(self, blueprintId) return blueprintId == "ueb0303" end
            pushOrder(t3, 9)   -- busy, but the only engineer that can place it

            ArmyBrains[1].Structures = { support }
            ArmyBrains[1].Engineers = { t1, t3 }
            RosterTick()

            support.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            for _ = 1, 30 do
                RosterTick()
            end

            assert(table.getn(buildCalls) == 0,
                "no lower tier stands in for a support factory, calls: "
                .. tostring(table.getn(buildCalls)))
            assert(JobCount(1) == 1, "the request stays open")

            -- The T3 engineer finishes its own order and takes the rebuild.
            t3.Idle = true
            t3.Queue = {}
            RosterTick()

            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].BlueprintId == "ueb0303",
                "built directly, got " .. tostring(buildCalls[1].BlueprintId))
            assert(buildCalls[1].Unit == t3)
        """)

    def test_the_upgrade_waits_while_the_factory_produces(self):
        """An upgrade order would drop the player's production: wait for idle."""
        lua = self.runtime()
        lua.execute(HELPERS + RECT + r"""
            __blueprints = {
                ueb0301 = { General = { UpgradesFrom = "ueb0201" }, Categories = { "FACTORY" } },
                ueb0201 = { General = { UpgradesFrom = "ueb0101" }, Categories = { "FACTORY" } },
                ueb0101 = { General = {}, Categories = { "FACTORY" } },
            }

            local hq = makeStructure({ 15, 0, 15 }, { Bp = "ueb0301" })
            local t2 = makeJobEngineer({ 12, 0, 12 })
            t2.CanBuild = function(self, blueprintId)
                return blueprintId == "ueb0101" or blueprintId == "ueb0201"
            end

            ArmyBrains[1].Structures = { hq }
            ArmyBrains[1].Engineers = { t2 }
            RosterTick()

            hq.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local base = makeStructure({ 15, 0, 15 }, { Bp = "ueb0101", Built = true, Progress = 0.4 })
            ArmyBrains[1].Structures = { base }
            RosterTick()
            base.Built = false
            base.GetCommandQueue = function(self) return self.Queue or {} end
            base.Queue = {}
            t2.Idle = true
            t2.Queue = {}
            RosterTick()
            RosterTick()

            local upgrades = table.getn(upgradeCalls)
            assert(upgrades == 1, "upgrades: " .. tostring(upgrades))
            assert(upgradeCalls[upgrades].BlueprintId == "ueb0201")
            assert(upgradeCalls[upgrades].Unit == base)
            assert(table.getn(buildCalls) == 1,
                "calls: " .. tostring(table.getn(buildCalls)))

            -- The T2 upgrade finished (the mock keeps a structure "under
            -- construction" after an order, the engine swaps the blueprint).
            base.Built = false
            base.Work = 1

            -- The player is producing from the new HQ: no upgrade order may drop
            -- that production.
            base.Blueprint = {
                BlueprintId = "ueb0201", General = { UpgradesFrom = "ueb0101" },
                Categories = { "FACTORY" },
            }
            base.Queue = { { commandType = 20, blueprintId = "uel0201" } }
            t2.Idle = true
            t2.Queue = {}
            for _ = 1, 5 do
                RosterTick()
            end

            assert(table.getn(upgradeCalls) == 1,
                "the producing factory is left alone, upgrades: "
                .. tostring(table.getn(upgradeCalls)))
            assert(jobMetrics().CascadeUpgradeWaits == 1,
                "waits: " .. tostring(jobMetrics().CascadeUpgradeWaits))
            assert(JobCount(1) == 1, "the request is still open")

            -- Production finished: the last rung is ordered on the HQ itself.
            base.Queue = {}
            base.Built = false
            for _ = 1, 20 do
                RosterTick()
            end
            upgrades = table.getn(upgradeCalls)
            assert(upgrades == 2, "upgrades: " .. tostring(upgrades))
            assert(upgradeCalls[upgrades].BlueprintId == "ueb0301",
                "got " .. tostring(upgradeCalls[upgrades].BlueprintId))
        """)

    def test_a_freed_higher_tier_engineer_takes_the_walking_order(self):
        """Nothing was built yet: the better engineer gets the order, the walker is called off."""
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
            -- The only engineer that could place the T3 is busy when the cell falls.
            local t3 = makeJobEngineer({ 18, 0, 18 })
            t3.CanBuild = function(self, blueprintId) return true end
            pushOrder(t3, 9)

            ArmyBrains[1].Structures = { mex }
            ArmyBrains[1].Engineers = { t2, t3 }
            RosterTick()

            mex.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            -- The wait runs out and the lower tier is sent walking.
            for _ = 1, 60 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].Unit == t2, "the T2 engineer was sent")
            assert(table.getn(t2.Queue) == 1, "and it is walking")

            -- Nothing has been built yet. The T3 engineer comes free: it takes the
            -- order and the walking T2 is called off.
            t3.Idle = true
            t3.Queue = {}
            RosterTick()

            local calls = table.getn(buildCalls)
            assert(calls == 2, "the order moved, calls: " .. tostring(calls))
            assert(buildCalls[calls].Unit == t3,
                "given to the tier 3 engineer")
            assert(buildCalls[calls].BlueprintId == buildCalls[1].BlueprintId,
                "the same building is ordered, only by the right engineer")
            local buildLeft = false
            for index = 1, table.getn(t2.Queue) do
                if t2.Queue[index].commandType == 7 then
                    buildLeft = true
                end
            end
            assert(not buildLeft, "the walking T2 build order is cancelled")
            assert(jobMetrics().TierPreemptions == 1,
                "preemptions: " .. tostring(jobMetrics().TierPreemptions))
            assert(JobCount(1) == 1, "still one order for the cell")
            assert(PendingCount(1) == 0, "and no second order in the queue")

            -- A foundation now exists: from here on the order is not taken away
            -- any more, the climb back handles the tier.
            local foundation = makeStructure({ 15, 0, 15 }, { Bp = "ueb1301", Built = true, Progress = 0.1 })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            calls = table.getn(buildCalls)
            assert(calls == 2, "a started build is never pulled from under the builder")
        """)

    def test_a_builder_that_started_is_never_pulled_off_the_foundation(self):
        """The snapshot lags a scan: an engineer already Building is not replaced."""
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
            for _ = 1, 60 do
                RosterTick()
            end
            assert(table.getn(buildCalls) == 1, "calls: " .. tostring(table.getn(buildCalls)))
            assert(buildCalls[1].Unit == t2)

            -- The T2 has started laying the foundation, but the scan has not seen
            -- it yet: nothing may be taken away, because putting a better building
            -- there would mean reclaiming this one first.
            t2.States.Building = true
            t3.Idle = true
            t3.Queue = {}
            for _ = 1, 3 do
                RosterTick()
            end

            assert(table.getn(buildCalls) == 1,
                "the started foundation stays with its builder, calls: "
                .. tostring(table.getn(buildCalls)))
            assert(jobMetrics().TierPreemptions == 0,
                "preemptions: " .. tostring(jobMetrics().TierPreemptions))
            assert(JobCount(1) == 1, "the request is still open")
        """)


if __name__ == "__main__":
    unittest.main()
