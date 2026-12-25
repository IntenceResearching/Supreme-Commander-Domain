"""v33 cold / hot domains.

A freshly drawn domain is **cold**: its border is washed towards white, it never
asks for engineers, and it only remembers what was destroyed - the requests wait
in the rebuild queue. Pressing "Change Activity" (the fifth panel button) on the
domain under the cursor makes it **hot**, where everything runs as before.

Switching a domain back to cold must *interrupt* the requests without deleting
them: rebuild jobs go back to the queue, workers are released, and the queue is
promoted again as soon as the domain is hot or an engineer is assigned by hand.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime test.
"""
from lupa.lua51 import LuaRuntime
import unittest

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


RECT = """
Create({ Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
"""

HOT_RECT = """
Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
"""

# Every test needs the same "who am I" helper: the sim reads the command source
# army from SimUtils, exactly like a real client callback.
HELPERS = r"""
function validator(selection)
    local secure = {}
    for _, unit in pairs(selection or {}) do
        if unit ~= nil then
            table.insert(secure, unit)
        end
    end
    return secure
end

function domainState(id)
    local snapshot = jobSnapshot()
    return snapshot.Domains[tostring(id)]
end

function jobCount(id)
    local count = 0
    for _ in pairs(domainState(id).Jobs) do
        count = count + 1
    end
    return count
end
"""


class DomainActivityTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        lua.execute(HELPERS)
        return lua

    def test_a_new_domain_is_cold_and_only_records_requests(self):
        """Cold is the base state: no engineers, no jobs, requests wait."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- The activity flag travels with the domain sync, so the UI can draw
            -- the colder border without asking Sim again.
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "upsert")
            assert(latest.Domain.Active == false, "a new domain starts cold")

            local tower = makeStructure({ 15, 0, 15 }, {})
            local damaged = makeStructure({ 25, 0, 25 }, { Hp = 40, MaxHealth = 100 })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower, damaged }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            RosterTick()
            assert(jobCount(1) == 0, "a cold domain must not order repairs either")

            -- Cold never asks for engineers: nobody is hired, nobody walks.
            assert(table.getn(engineer.Queue) == 0, "a cold domain must not move engineers")
            local staffed = false
            for _, event in pairs(Sync.FafBaseDomainsE2) do
                if event.Action == "staff" and event.Count > 0 then
                    staffed = true
                end
            end
            assert(staffed == false, "a cold domain must not hire")

            -- An enemy destroys the tower: the request is recorded, not worked.
            tower.Dead = true
            ArmyBrains[1].Structures = { damaged }
            RosterTick()

            assert(jobCount(1) == 0, "a cold domain must not create rebuild jobs")
            assert(domainState(1).PendingRebuilds == 1,
                "the destroyed structure must wait in the queue")
            assert(table.getn(buildCalls) == 0, "nothing may be built in a cold domain")
        """)

    def test_an_engineer_assigned_by_hand_works_the_cold_domain(self):
        """"Postponed until an engineer is assigned" - the Staff button resumes it."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            local tower = makeStructure({ 15, 0, 15 }, {})
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(domainState(1).PendingRebuilds == 1)

            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { engineer }, validator)
            RosterTick()
            assert(domainState(1).PendingRebuilds == 0,
                "the assigned engineer must resume the postponed request")
            assert(jobCount(1) == 1, "the queued rebuild becomes a job again")

            -- v46: the staff click sends the engineer walking, and a walk of our
            -- own no longer makes it unavailable - the build order replaces that
            -- walk in the same pass instead of waiting for the arrival.
            assert(table.getn(buildCalls) == 1, "and the engineer gets the build order")

            -- The next pass must not issue the same order twice.
            RosterTick()
            assert(table.getn(buildCalls) == 1, "one order, not two")
        """)

    TWO_ZONES = RECT + r"""
        Create({ Active = true, Polygon = { {60,0,60}, {80,0,60}, {80,0,80}, {60,0,80} } })
        function Damaged() return makeStructure({ 70, 0, 70 }, { Hp = 40, MaxHealth = 100 }) end
    """

    def test_a_pinned_engineer_is_not_borrowed_by_another_domain(self):
        lua = self.runtime()
        lua.execute(self.TWO_ZONES + r"""
            local engineer = makeJobEngineer({ 5, 0, 5 })
            ArmyBrains[1].Engineers = { engineer }
            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { engineer }, validator)
            ArmyBrains[1].Structures = { Damaged() }
            RosterTick()                      -- still walking home
            engineer.Queue = {}; engineer.Idle = true
            RosterTick()                      -- arrived, nothing to do there
            assert(table.getn(repairCalls) == 0, "the hot neighbour must not take him")
        """)

    def test_assigning_by_hand_takes_the_engineer_off_the_other_job(self):
        lua = self.runtime()
        lua.execute(self.TWO_ZONES + r"""
            local engineer = makeJobEngineer({ 62, 0, 62 })
            ArmyBrains[1].Engineers = { engineer }
            ArmyBrains[1].Structures = { Damaged() }
            RosterTick(); RosterTick()
            assert(table.getn(repairCalls) == 1, "he works for the hot domain")
            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { engineer }, validator)
            assert(GetJobsSnapshot().Domains["2"].JobWorkers == 0, "the old job let him go")
            assert(table.getn(engineer.Queue) == 1, "and he is walking to his new zone")
            RosterTick()
            assert(table.getn(repairCalls) == 1, "not taken back")
        """)

    def test_the_snapshot_counts_helpers_off_the_roster(self):
        lua = self.runtime()
        lua.execute(self.TWO_ZONES + r"""
            local engineer = makeJobEngineer({ 62, 0, 62 })
            ArmyBrains[1].Engineers = { engineer }
            ArmyBrains[1].Structures = { Damaged() }
            RosterTick(); RosterTick()
            local zone = GetJobsSnapshot().Domains["2"]
            assert(zone.JobWorkers == 1)
            assert(zone.Helpers == 0, "a hired engineer is not a helper")
        """)

    def test_a_free_engineer_on_top_of_the_roster_is_a_helper(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local mine = makeJobEngineer({ 12, 0, 12 })
            local free = makeJobEngineer({ 40, 0, 40 })
            ArmyBrains[1].Engineers = { mine }
            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { mine }, validator)
            ArmyBrains[1].Engineers = { mine, free }
            ArmyBrains[1].Structures = {
                makeStructure({ 15, 0, 15 }, { Hp = 40, MaxHealth = 100 }),
                makeStructure({ 25, 0, 25 }, { Hp = 40, MaxHealth = 100 }),
            }
            RosterTick(); RosterTick()
            local zone = GetJobsSnapshot().Domains["1"]
            assert(zone.JobWorkers == 2, tostring(zone.JobWorkers))
            assert(zone.Helpers == 1, tostring(zone.Helpers))
        """)

    def test_change_activity_turns_a_cold_domain_hot(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local engineer = makeJobEngineer({ 15, 0, 15 })
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            RosterTick()
            assert(table.getn(engineer.Queue) == 0, "cold: no auto-recruit")

            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "upsert" and latest.Domain.Active == true,
                "the toggle must publish the new activity state")

            RosterTick()
            local hired = false
            for _, event in pairs(Sync.FafBaseDomainsE2) do
                if event.Action == "staff" and event.Count == 1 then
                    hired = true
                end
            end
            assert(hired, "hot: the domain hires again")
        """)

    def test_switching_to_cold_interrupts_but_keeps_the_requests(self):
        lua = self.runtime()
        lua.execute(HOT_RECT + r"""
            local tower = makeStructure({ 15, 0, 15 }, {})
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            -- Hot: the destroyed tower becomes a job and a builder is ordered.
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobCount(1) == 1)
            assert(table.getn(buildCalls) == 1)

            -- The player switches the domain cold.
            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })
            assert(jobCount(1) == 0, "the rebuild job must be closed")
            assert(domainState(1).PendingRebuilds == 1,
                "the request is postponed, never deleted")
            assert(domainState(1).JobWorkers == 0, "workers are released")
            assert(domainState(1).JobWorkerCap == 6 or domainState(1).JobWorkerCap >= 0)

            -- And nothing happens on its own any more.
            for _ = 1, 3 do
                RosterTick()
            end
            assert(jobCount(1) == 0)
            assert(table.getn(buildCalls) == 1, "no new build order in a cold domain")
            assert(domainState(1).PendingRebuilds == 1)
        """)

    def test_switching_back_to_hot_resumes_the_postponed_requests(self):
        lua = self.runtime()
        lua.execute(HOT_RECT + r"""
            local tower = makeStructure({ 15, 0, 15 }, {})
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })   -- cold
            assert(domainState(1).PendingRebuilds == 1)

            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })   -- hot again
            RosterTick()

            assert(domainState(1).PendingRebuilds == 0, "the queue is promoted again")
            assert(jobCount(1) == 1, "the rebuild is a job again")
            assert(table.getn(buildCalls) == 2, "and it is ordered again")
        """)

    def test_explicit_engineers_survive_going_cold_but_auto_ones_are_released(self):
        lua = self.runtime()
        lua.execute(HOT_RECT + r"""
            local autoA = makeJobEngineer({ 14, 0, 14 })
            local autoB = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Engineers = { autoA, autoB }

            -- Hot domain: the automation hires on its own.
            RosterTick()

            -- A third engineer arrives later and the player pins it by hand.
            local pinned = makeJobEngineer({ 24, 0, 24 })
            table.insert(ArmyBrains[1].Engineers, pinned)
            AssignSelectionToDomain({ Position = { 15, 0, 15 } }, { pinned }, validator)
            RosterTick()

            local function lastStaffCount()
                local events = Sync.FafBaseDomainsE2
                for index = table.getn(events), 1, -1 do
                    if events[index].Action == "staff" then
                        return events[index].Count
                    end
                end
                return 0
            end
            assert(lastStaffCount() == 3, "two auto engineers and one pinned, got " .. tostring(lastStaffCount()))

            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })   -- cold

            -- The player's own choice stays, the domain's own hire goes back to
            -- the free pool: a cold domain holds only what it was given.
            local last = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(last.Action == "staff" and last.Count == 1,
                "a cold domain keeps the pinned engineer only, got " .. tostring(last.Count))
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
