"""v68 Sim-side tests: engineer reach, and walks over unit tables in a fixed order.

Lupa mocks from test_auto_recruit.py; they do not replace a FAF runtime test.

Zone used throughout: x and z in 10..30, so its size S is 20 and the reach
margins are small 1*S = 20, medium 2*S = 40, large 4*S = 80 (whole map: none).
Small therefore reaches x <= 50, medium x <= 70, large x <= 110.
"""
from pathlib import Path
import re
import unittest

from lupa.lua51 import LuaRuntime

from test_auto_recruit import MOCKS, SIM_SOURCE


ZONE = "Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })"


class EngineerReachTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_each_reach_level_admits_engineers_up_to_its_margin(self):
        # (engineer x, recruited at level 1, 2, 3, 4)
        cases = [
            (45, (1, 1, 1, 1)),
            (65, (0, 1, 1, 1)),
            (100, (0, 0, 1, 1)),
            (200, (0, 0, 0, 1)),
        ]
        for x, expected in cases:
            for level in (1, 2, 3, 4):
                lua = self.runtime()
                lua.execute(
                    "SetReachLevel({ Level = %d })\n"
                    "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { %d, 0, 20 } }) }\n"
                    "%s\n"
                    "assert(latestStaffCount(1) == %d, 'x=%d level=%d got ' .. tostring(latestStaffCount(1)))\n"
                    % (level, x, ZONE, expected[level - 1], x, level)
                )

    def test_a_reach_limit_belongs_to_the_player_who_set_it(self):
        lua = self.runtime()
        lua.execute(
            "sourceArmy = 2\n"
            "SetReachLevel({ Level = 1 })\n"
            "sourceArmy = 1\n"
            "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { 200, 0, 20 } }) }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1, 'army 1 keeps the whole map')\n"
        )

    def test_a_tighter_reach_never_releases_engineers_already_inside(self):
        lua = self.runtime()
        lua.execute(
            "SetReachLevel({ Level = 4 })\n"
            "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { 200, 0, 20 } }) }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1)\n"
            "SetReachLevel({ Level = 1 })\n"
            "RosterTick()\n"
            "assert(latestStaffCount(1) == 1, 'the engineer stays: keep-all rule')\n"
        )

    def test_invalid_levels_are_ignored_and_the_whole_map_stays(self):
        lua = self.runtime()
        lua.execute(
            "SetReachLevel({ Level = 9 })\n"
            "SetReachLevel({ Level = 0 })\n"
            "SetReachLevel({})\n"
            "SetReachLevel(nil)\n"
            "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { 200, 0, 20 } }) }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1, 'invalid levels must not limit anything')\n"
        )

    def test_a_manual_click_cannot_pull_in_an_engineer_outside_the_reach(self):
        lua = self.runtime()
        lua.execute(
            "SetReachLevel({ Level = 1 })\n"
            "far = makeEngineer({ EntityId = 8, Tech = 1, Position = { 200, 0, 20 } })\n"
            "near = makeEngineer({ EntityId = 9, Tech = 1, Position = { 15, 0, 20 } })\n"
            "worldUnits = { far, near }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1, 'auto-recruit took only the near one')\n"
            "AssignSelectionToDomain({ Position = { 20, 0, 20 } }, { far }, function(s) return s end)\n"
            "assert(latestStaffCount(1) == 1, 'far engineer refused by a manual click')\n"
        )


class PlayerOrderReleaseTests(unittest.TestCase):
    """v69: a player's order releases a member the mod put on the domain."""

    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_player_build_order_releases_a_recruited_engineer(self):
        lua = self.runtime()
        lua.execute(
            "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { 80, 0, 20 } }) }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1, 'recruited first')\n"
            "local unit = worldUnits[1]\n"
            "unit.Idle = false\n"
            "unit.Queue = { { _c_object = {}, commandType = 5, x = 50, y = 0, z = 50 } }\n"
        )
        lua.execute("RosterTick()\n")
        assert lua.eval("latestStaffCount(1)") == 0, "player order must release the member"

    def test_the_mods_own_walk_to_the_domain_is_not_a_player_order(self):
        lua = self.runtime()
        lua.execute(
            "worldUnits = { makeEngineer({ EntityId = 7, Tech = 1, Position = { 80, 0, 20 } }) }\n"
            + ZONE + "\n"
            "assert(latestStaffCount(1) == 1, 'recruited first')\n"
            "assert(#worldUnits[1].Queue == 1, 'the mod issued one tracked walk')\n"
        )
        lua.execute("RosterTick()\n")
        assert lua.eval("latestStaffCount(1)") == 1, "the mod's own walk must not release the member"


class DeterministicWalkTests(unittest.TestCase):
    """pairs() visits unit-keyed tables in memory-address order, which differs
    between the machines of one game. A first-match walk over such a table
    desynchronised a real game (game_238023 / game_376071, beat 12173). The walks
    listed here must go through SortedUnitKeys, and only the one explicitly
    order-free walk may stay a raw pairs().
    """

    UNIT_TABLES = (
        r"domain\.Members", r"job\.Workers", r"victim\.Workers", r"existing\.Workers",
        r"members", r"structures", r"seen", r"domain\.Structures", r"Moves\.ByUnit",
    )

    def test_unit_keyed_tables_are_walked_in_entity_order(self):
        pattern = re.compile(
            r"for \w+(?:, \w+)? in pairs\((?:%s)\) do" % "|".join(self.UNIT_TABLES)
        )
        raw = pattern.findall(SIM_SOURCE)
        self.assertEqual(len(raw), 1, "raw pairs() walks left: %r" % raw)
        # The one left is the shield-candidate list, which is sorted afterwards
        # by ratio and EntityId, so its input order cannot change the result.
        index = SIM_SOURCE.index(raw[0])
        self.assertIn("Park.IsShield(unit)", SIM_SOURCE[index:index + 200])


if __name__ == "__main__":
    unittest.main()
