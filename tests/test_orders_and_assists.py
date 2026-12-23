"""v55: a rebuilt building keeps its rally point, its standing orders and the
engineers that were assisting it.

Field report: the production queue came back (E6) but the rally point the player
set for the factory, and the move/patrol/attack markers of any other building,
were lost; engineers that assisted a building stopped assisting the replacement.
All three are plain Sim data (GetRallyPoint, GetCommandQueue, IssueGuard), so
remembering and re-issuing them cannot desync - see test_sim_determinism.py.
"""
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE, RECT


ORDER_MOCKS = r"""
-- v55: rally point / standing orders / guard assist mocks on top of the shared
-- structure mock.
rallyCalls = {}
patrolCalls = {}
attackCalls = 0
movePositions = {}

-- The shared mocks count move calls; this wrapper also keeps the positions, so a
-- test can tell the mod's marker restore from an engineer walking somewhere.
local originalIssueMove = IssueMove
IssueMove = function(units, position)
    table.insert(movePositions, { position[1], position[2], position[3] })
    return originalIssueMove(units, position)
end

IssueFactoryRallyPoint = function(units, position)
    table.insert(rallyCalls, {
        Unit = units[1],
        Position = { position[1], position[2], position[3] },
    })
    return { commandType = 3 }
end

IssuePatrol = function(units, position)
    table.insert(patrolCalls, { Unit = units[1], Position = position })
    return { commandType = 16 }
end

IssueAttack = function(units, target)
    attackCalls = attackCalls + 1
    return { commandType = 9, target = target }
end

makeOrdered = function(position, opts)
    opts = opts or {}
    local unit = makeStructure(position, opts)
    unit.Rally = opts.Rally
    unit.Queue = opts.Queue or {}
    function unit:GetRallyPoint() return self.Rally end
    function unit:GetCommandQueue() return self.Queue end
    return unit
end
"""


HELPERS = """
local function structureCount()
    local count = 0
    for _, army in pairs(ArmyBrains) do
        if army.Structures then
            for _ in pairs(army.Structures) do
                count = count + 1
            end
        end
    end
    return count
end
"""


class OrdersAndAssistsTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(ORDER_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_rebuilt_building_gets_its_rally_point_and_move_marker_back(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local factory = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Rally = { 40, 0, 40 },
                Queue = { { type = "Move", x = 40, y = 0, z = 40 } },
            })
            factory.Blueprint = {
                BlueprintId = "ueb1101",
                CategoriesHash = { FACTORY = true, STRUCTURE = true },
                Categories = { "FACTORY", "STRUCTURE" },
            }
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { factory }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()                       -- rally point and markers are remembered

            factory.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local foundation = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb1101", Built = true, Progress = 0.3,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()

            foundation.Built = false
            RosterTick()

            assert(table.getn(rallyCalls) == 1,
                "rally calls: " .. tostring(table.getn(rallyCalls)))
            assert(rallyCalls[1].Position[1] == 40 and rallyCalls[1].Position[3] == 40,
                "the rally point came back where the player put it")
            local markerBack = false
            for index = 1, table.getn(movePositions) do
                local position = movePositions[index]
                if position[1] == 40 and position[3] == 40 then
                    markerBack = true
                end
            end
            assert(markerBack, "the move marker came back on its cell")
            assert((jobMetrics().StandingOrdersRestored or 0) == 2,
                "restored: " .. tostring(jobMetrics().StandingOrdersRestored))
        """)

    def test_a_patrol_marker_survives_the_rebuild(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local radar = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb3101",
                Queue = { { type = "Patrol", x = 25, y = 0, z = 25 } },
            })
            local engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { radar }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()

            radar.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local foundation = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb3101", Built = true, Progress = 0.5,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            foundation.Built = false
            RosterTick()

            assert(table.getn(patrolCalls) == 1,
                "patrol calls: " .. tostring(table.getn(patrolCalls)))
            assert(patrolCalls[1].Position[1] == 25 and patrolCalls[1].Position[3] == 25)
        """)

    def test_the_second_building_of_a_pass_keeps_its_patrol(self):
        """v63: one shared sampling clock read only the first building a minute."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            local first = makeOrdered({ 14, 0, 14 }, {})
            local second = makeOrdered({ 22, 0, 22 }, { Queue = { { type = "Patrol", x = 25, y = 0, z = 25 } } })
            ArmyBrains[1].Structures = { first, second }
            ArmyBrains[1].Engineers = { makeJobEngineer({ 12, 0, 12 }) }
            RosterTick()
            second.Dead = true
            ArmyBrains[1].Structures = { first }
            RosterTick()
            RosterTick()
            local new = makeOrdered({ 22, 0, 22 }, {})
            ArmyBrains[1].Structures = { first, new }
            for _ = 1, 4 do RosterTick() end
            assert(table.getn(patrolCalls) == 1, "patrols: " .. table.getn(patrolCalls))
        """)

    def test_a_demolished_building_takes_its_markers_with_it(self):
        """E5: a deliberate demolition must not come back, orders included."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            local factory = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Rally = { 40, 0, 40 },
                Queue = { { type = "Move", x = 40, y = 0, z = 40 } },
            })
            factory.Blueprint = {
                BlueprintId = "ueb1101",
                CategoriesHash = { FACTORY = true, STRUCTURE = true },
                Categories = { "FACTORY", "STRUCTURE" },
            }
            ArmyBrains[1].Structures = { factory }
            ArmyBrains[1].Engineers = { makeJobEngineer({ 12, 0, 12 }) }
            RosterTick()

            MarkOwnerSelfDestruct({ factory })
            factory.Dead = true
            ArmyBrains[1].Structures = {}
            for _ = 1, 5 do
                RosterTick()
            end

            assert(jobMetrics().RebuildCreated == 0, "no rebuild of a demolished cell")
            assert(table.getn(rallyCalls) == 0, "and nothing to restore it on")
        """)

    def test_the_engineers_assisting_a_building_follow_it_to_the_replacement(self):
        """v55: guard-assist must survive a rebuild.

        Sim has no "who assists this" query, but an assisting engineer carries a
        Guard command in its queue - one queue read per engineer per pass answers
        it, and the replacement gets the same assistants back.
        """
        lua = self.runtime()
        lua.execute(RECT + r"""
            local tower = makeOrdered({ 15, 0, 15 }, { Bp = "ueb3101" })

            local helper = makeJobEngineer({ 12, 0, 12 })
            helper.Idle = false                       -- busy: it is doing the assisting
            helper.Queue = { { type = "Guard", target = tower } }

            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { helper, makeJobEngineer({ 20, 0, 20 }) }
            RosterTick()                              -- the relationship is remembered

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            helper.Queue = {}                         -- the engine drops a guard of a dead unit
            RosterTick()

            local foundation = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb3101", Built = true, Progress = 0.4,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            foundation.Built = false
            RosterTick()

            assert(table.getn(guardCalls) >= 1,
                "guard calls: " .. tostring(table.getn(guardCalls)))
            local last = guardCalls[table.getn(guardCalls)]
            assert(last.Target == foundation, "the helper guards the replacement")
            assert((jobMetrics().GuardAssistsRestored or 0) >= 1,
                "restored: " .. tostring(jobMetrics().GuardAssistsRestored))
        """)

    def test_a_numeric_command_code_is_read_through_faf_command_data(self):
        """Sim queue entries carry numeric codes; the names live in FAF data."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            import = function(path)
                if path == "/lua/sim/commands/shared.lua" then
                    return { UnitQueueDataToCommand = {
                        [2] = { Type = "Move" },
                        [13] = { Type = "Guard" },
                        [16] = { Type = "Patrol" },
                    } }
                end
                return {}
            end

            local radar = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb3101",
                Queue = { { commandType = 2, x = 33, y = 0, z = 33 } },
            })
            ArmyBrains[1].Structures = { radar }
            ArmyBrains[1].Engineers = { makeJobEngineer({ 12, 0, 12 }) }
            RosterTick()

            radar.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local foundation = makeOrdered({ 15, 0, 15 }, {
                Bp = "ueb3101", Built = true, Progress = 0.4,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            foundation.Built = false
            RosterTick()

            local markerBack = false
            for index = 1, table.getn(movePositions) do
                if movePositions[index][1] == 33 then
                    markerBack = true
                end
            end
            assert(markerBack, "the numeric code was understood as a move marker")
        """)


if __name__ == "__main__":
    unittest.main()
