"""Isolated Lupa tests for the Desync Probe fingerprint (desync-probe/lua/sim/desync_probe.lua).

The fingerprint is what turns "Desync at beat 1" into a named difference: it
records the sim-mod mount order and the state of every unit alive at start, so
two client logs can be compared line by line. These tests pin the properties the
comparator relies on: stable order, sorted units, order-independent output for
identical state, and a different hash as soon as one blueprint value changes.

Since v30 the fingerprint lives in its own passive mod (`desync-probe/`), so the
tests read the probe's module and hook, not the gameplay mod's.
"""

from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "desync-probe"
SOURCE = (PROBE / "lua/sim/desync_probe.lua").read_text()
HOOK_SOURCE = (PROBE / "hook/lua/SimCallbacks.lua").read_text()

MOCKS = r"""
table.getn = table.getn or function(values) return #values end
math.mod = math.mod or math.fmod

logs = {}
threads = {}
categories = { ALLUNITS = 1 }

LOG = function(message) table.insert(logs, message) end
WARN = function(message) table.insert(logs, message) end
ForkThread = function(thread) table.insert(threads, thread) end
WaitTicks = function(ticks) end

function buildUnits(spec)
    local units = {}
    for _, entry in ipairs(spec) do
        local unit = {
            Army = entry.army,
            EntityId = entry.id,
            UnitId = entry.bp,
            GetMaxHealth = function(self) return entry.hp end,
            GetBlueprint = function(self)
                return {
                    Economy = {
                        BuildCostMass = entry.mass,
                        BuildCostEnergy = entry.energy,
                        BuildTime = entry.time,
                    },
                    Defense = { Shield = { ShieldMaxHealth = entry.shield or 0 } },
                }
            end,
        }
        table.insert(units, unit)
    end
    return units
end

function buildBrains(specByArmy)
    local brains = {}
    for army, spec in pairs(specByArmy) do
        local units = buildUnits(spec)
        brains[army] = {
            GetListOfUnits = function(self, category, needIdle)
                -- Reverse order on purpose: the fingerprint must sort by entity id.
                local reversed = {}
                for index = table.getn(units), 1, -1 do
                    table.insert(reversed, units[index])
                end
                return reversed
            end,
        }
    end
    return brains
end
"""


def make_runtime(armies, mods, game_tick="function() return 2 end"):
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(MOCKS)
    lua.execute(game_tick and f"GameTick = {game_tick}" or "GameTick = nil")

    mod_lines = []
    for index, (uid, version, location) in enumerate(mods, 1):
        mod_lines.append(
            "{{ uid = '{uid}', version = '{version}', location = '{location}' }}".format(
                uid=uid, version=version, location=location
            )
        )
    lua.execute("__active_mods = { " + ", ".join(mod_lines) + " }")

    army_specs = []
    for army, units in armies.items():
        unit_specs = []
        for unit in units:
            unit_specs.append(
                "{{ army = {army}, id = {id}, bp = '{bp}', hp = {hp}, mass = {mass}, "
                "energy = {energy}, time = {time}, shield = {shield} }}".format(army=army, **unit)
            )
        army_specs.append("[{army}] = {{ {units} }}".format(army=army, units=", ".join(unit_specs)))
    lua.execute("ArmyBrains = buildBrains({ " + ", ".join(army_specs) + " })")

    lua.execute(SOURCE)
    return lua


def records(lua):
    return list(lua.globals().logs.values())


def unit_lines(lua):
    return [line for line in records(lua) if line.startswith("[SCD_MODFINGER] unit ")]


class ModFingerprintTests(unittest.TestCase):
    MODS = [
        ("roguelike-mode-v31", 31, "/mods/roguelikemode"),
        ("supreme_commander_domain_29", 29, "/mods/faf-base-domains"),
        ("9e8ea941-c306-aaaf-b367-u00000026000", 26, "/mods/blackopsfaf-unleashed"),
    ]
    ARMIES = {
        1: [
            dict(id=101, bp="uel0001", hp=10000, mass=500, energy=5000, time=60, shield=0),
            dict(id=102, bp="uel0201", hp=240, mass=36, energy=120, time=12, shield=0),
        ],
        2: [
            dict(id=201, bp="ual0001", hp=10000, mass=500, energy=5000, time=60, shield=0),
        ],
    }

    def test_records_the_mount_order_the_engine_used(self):
        lua = make_runtime(self.ARMIES, self.MODS)
        lua.execute("Run()")
        order = [line for line in records(lua) if line.startswith("[SCD_MODFINGER] order ")]
        self.assertEqual(len(order), 3)
        self.assertTrue(order[0].startswith("[SCD_MODFINGER] order 1 roguelike-mode-v31 v31 /mods/roguelikemode"))
        self.assertTrue(order[2].startswith("[SCD_MODFINGER] order 3 9e8ea941-c306-aaaf-b367-u00000026000 v26"))
        self.assertIn("[SCD_MODFINGER] order-total n=3 h=", "\n".join(records(lua)))

    def test_units_are_sorted_by_entity_id_not_by_engine_order(self):
        lua = make_runtime(self.ARMIES, self.MODS)
        lua.execute("Run()")
        ids = [line.split(" id=")[1].split(" ")[0] for line in unit_lines(lua)]
        self.assertEqual(ids, ["101", "102", "201"])

    def test_identical_state_produces_identical_lines_in_any_iteration_order(self):
        first = make_runtime(self.ARMIES, self.MODS)
        first.execute("Run()")
        second = make_runtime(self.ARMIES, self.MODS)
        second.execute("Run()")
        self.assertEqual(records(first), records(second))

    def test_different_blueprint_values_change_the_hash(self):
        reference = make_runtime(self.ARMIES, self.MODS)
        reference.execute("Run()")
        altered = {army: [dict(unit) for unit in units] for army, units in self.ARMIES.items()}
        altered[1][0]["hp"] = 9500
        changed = make_runtime(altered, self.MODS)
        changed.execute("Run()")

        reference_tail = [line for line in records(reference) if " end " in line or " sum " in line]
        changed_tail = [line for line in records(changed) if " end " in line or " sum " in line]
        self.assertNotEqual(reference_tail, changed_tail)

    def test_a_different_mount_order_changes_the_order_records(self):
        reordered = [self.MODS[1], self.MODS[0], self.MODS[2]]
        first = make_runtime(self.ARMIES, self.MODS)
        first.execute("Run()")
        second = make_runtime(self.ARMIES, reordered)
        second.execute("Run()")

        first_order = [line for line in records(first) if " order " in line or "order-total" in line]
        second_order = [line for line in records(second) if " order " in line or "order-total" in line]
        self.assertNotEqual(first_order, second_order)

    def test_missing_engine_api_does_not_raise(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute("GameTick = function() return 2 end")
        lua.execute("__active_mods = {}")
        lua.execute("categories = {}")
        lua.execute(SOURCE)
        lua.execute("Run()")
        text = "\n".join(records(lua))
        self.assertIn("[SCD_MODFINGER] end mods=0 units=0 h=0 reason=api", text)

    def test_strangely_shaped_units_are_skipped_without_raising(self):
        lua = make_runtime(self.ARMIES, self.MODS)
        lua.execute(
            "ArmyBrains[3] = { GetListOfUnits = function() return { { Army = 3 }, 'junk' } end }"
        )
        lua.execute("Run()")
        self.assertIn("[SCD_MODFINGER] end mods=3 units=3", "\n".join(records(lua)))

    def test_schedule_forks_one_thread_and_runs_both_samples(self):
        lua = make_runtime(self.ARMIES, self.MODS)
        lua.execute("Schedule() Schedule()")
        self.assertEqual(lua.execute("return table.getn(threads)"), 1)
        lua.execute("threads[1]()")
        text = "\n".join(records(lua))
        self.assertIn("[SCD_MODFINGER] begin v=1 tick=2", text)
        self.assertIn("[SCD_MODFINGER] state t300 tick=2 units=3 h=", text)

    def test_hook_starts_the_fingerprint_and_contains_failures(self):
        self.assertIn("/lua/sim/desync_probe.lua", HOOK_SOURCE)
        self.assertIn("pcall(probe.Schedule)", HOOK_SOURCE)


if __name__ == "__main__":
    unittest.main()
