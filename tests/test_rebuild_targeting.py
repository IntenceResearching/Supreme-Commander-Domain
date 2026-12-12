"""Rebuild *targeting* regressions from the 2026-12-12 stress test.

`game_28258804` (a coop stress run on `supreme_commander_domain_27`) showed three
symptoms that all come from the same place - the rebuild job picked the wrong
target or the wrong cell:

* a building was ordered as a **fresh construction of an in-place upgrade
  blueprint** ("HQ T2", which can only exist as an upgrade of HQ T1);
* buildings finished **inside each other**, because one cell sat in two
  overlapping domains and both domains ordered their own foundation on it;
* structures were ordered **where a building already stood**.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime test.
"""
from lupa.lua51 import LuaRuntime
import unittest

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


# Two overlapping rectangles: (10..30) and (20..40). The structure at (25, 25)
# stands inside both of them, which is exactly what overlapping stress-test
# domains do.
OVERLAPPING_RECTS = r"""
Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
Create({ Active = true, Polygon = { { 20, 0, 20 }, { 40, 0, 20 }, { 40, 0, 40 }, { 20, 0, 40 } } })
"""


class RebuildTargetingTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_upgrade_only_blueprint_is_rebuilt_as_its_base_never_itself(self):
        """A blueprint with General.UpgradesFrom exists only as an upgrade.

        Mods can expose the upgraded blueprint in the engineer's build menu, so
        `CanBuild` says yes. Building it from scratch is what produced the "T2
        HQ that is impossible a priori" report: the base of the chain is the only
        correct rebuild target.
        """
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })

            __blueprints = {
                -- UEF command centre: T2 upgrades the T1 in place.
                ueb1202 = { General = { UpgradesFrom = "ueb1102" } },
                ueb1102 = { General = {} },
            }

            local hqT2 = makeStructure({ 15, 0, 15 }, { Bp = "ueb1202" })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            -- A mod exposes both tiers in the build menu (BlackOps-style).
            engineer.CanBuild = function(self, bp)
                return bp == "ueb1102" or bp == "ueb1202"
            end

            ArmyBrains[1].Structures = { hqT2 }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick() -- baseline snapshot

            -- Enemy destroys the upgraded HQ.
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().RebuildCreated == 1)
            assert(table.getn(buildCalls) == 1, "the rebuild must order something")
            assert(buildCalls[1].BlueprintId == "ueb1102",
                "an in-place upgrade blueprint must never be built from scratch, got "
                .. tostring(buildCalls[1].BlueprintId))
        """)

    def test_overlapping_domains_never_rebuild_the_same_cell_twice(self):
        """One cell, two domains: exactly one domain may own the rebuild.

        Two foundations on one cell finish inside each other; `game_28258804`
        had 95 cells rebuilt by two different domains at once.
        """
        lua = self.runtime()
        lua.execute(OVERLAPPING_RECTS + r"""
            local shared = makeStructure({ 25, 0, 25 }, { Bp = "urb1102" })
            local engineerA = makeJobEngineer({ 12, 0, 12 })
            local engineerB = makeJobEngineer({ 38, 0, 38 })
            ArmyBrains[1].Structures = { shared }
            ArmyBrains[1].Engineers = { engineerA, engineerB }
            RosterTick() -- baseline: both domains snapshot the structure

            -- An enemy wipes it. Both domains notice the same vanished cell.
            ArmyBrains[1].Structures = {}
            RosterTick()

            local jobs = 0
            local building = 0
            for _, domainId in pairs({ "1", "2" }) do
                local domain = jobSnapshot().Domains[domainId]
                assert(domain ~= nil, "domain " .. domainId .. " is missing")
                for _, job in pairs(domain.Jobs) do
                    if job.Kind == "rebuild" then
                        jobs = jobs + 1
                    end
                end
                building = building + domain.PendingRebuilds
            end

            assert(jobs == 1,
                "both domains must not rebuild the same cell, rebuild jobs: " .. tostring(jobs))
            assert(building == 0,
                "the loser must not queue the same cell either, queued: " .. tostring(building))
            assert(jobMetrics().CrossDomainRebuildSkips >= 1,
                "the skipped duplicate must be counted")
            assert(table.getn(buildCalls) == 1,
                "only one engineer may place a foundation on that cell, got "
                .. tostring(table.getn(buildCalls)))
        """)

    def test_staff_callback_entry_point_assigns_and_releases(self):
        """v32: the panel Staff button routes through AssignSelectionToDomain.

        The automatic roster is unchanged: a manual assignment still marks the
        domain as explicitly managed and auto-fill stops for it, while a second
        click on the same engineer releases it again.
        """
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })

            local engineer = makeJobEngineer({ 15, 0, 15 })
            ArmyBrains[1].Engineers = { engineer }

            local function validator(selection)
                local secure = {}
                for _, unit in pairs(selection or {}) do
                    if unit ~= nil then
                        table.insert(secure, unit)
                    end
                end
                return secure
            end

            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { engineer }, validator)
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Count == 1,
                "the button must assign the selection to the domain")

            -- A second click on the same engineer releases it again.
            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { engineer }, validator)
            latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Count == 0,
                "a second staff click on the same engineer must release it")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
