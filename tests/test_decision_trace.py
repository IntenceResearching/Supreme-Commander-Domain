"""[DESYNC-TRACE] v74: the mod's Sim decisions have to be comparable between two
clients of one game.

Why this file exists. In games 28353500 and 28353558 the mod's own log lines are
identical on both clients up to the very beat on which the engine reported
`Checksum for beat ... mismatched`, and only diverge afterwards. So the state
difference that the checksum caught was produced by something the mod does in Sim
WITHOUT writing a line: issuing a unit order, clearing one, re-issuing a factory
queue, calling another mod's Sim code through the PSG bridge. A post-mortem of
such a desync is impossible; the decisions have to be written down as they happen.

These tests pin the three properties the trace must have to be usable as evidence:

1. every Sim mutation of the mod produces one line carrying the engine tick, the
   unit and the target, and every scan pass produces one digest line;
2. the same world produces byte-identical trace text twice (determinism);
3. a different engine list order produces the same trace (the engine's
   GetListOfUnits order is not a contract between clients - the mod's own
   Desync Probe says so in its header), so a diverging trace means the mod
   really decided differently and not that the engine enumerated differently.

They do not prove anything about a live game; they pin the instrument.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE, RECT


ROOT = Path(__file__).resolve().parents[1]
SIM_MODULE = ROOT / "lua/sim/domain_visual_prototype.lua"


def trace_of(lua):
    """All trace lines the mod wrote during the scenario, in order."""
    text = lua.eval("table.concat(logs, '\\n')")
    return [line for line in text.splitlines() if "[DESYNC-TRACE]" in line]


class DecisionTraceTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def scenario(self, reversed_order=False):
        """One damaged structure, one rebuild and three engineers, one pass.

        `reversed_order` hands the same units to the mod in the opposite list
        order - what a second client may legitimately see.
        """
        lua = self.runtime()
        order = "true" if reversed_order else "false"
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 50, MaxHealth = 100 })
            tower = makeStructure({ 22, 0, 22 }, {})
            near = makeJobEngineer({ 12, 0, 12 })
            middle = makeJobEngineer({ 20, 0, 20 })
            far = makeJobEngineer({ 28, 0, 28 })
            engineers = { near, middle, far }
            structures = { damaged, tower }
            if REVERSED then
                local flipped = {}
                for index = table.getn(engineers), 1, -1 do
                    table.insert(flipped, engineers[index])
                end
                engineers = flipped
                flipped = {}
                for index = table.getn(structures), 1, -1 do
                    table.insert(flipped, structures[index])
                end
                structures = flipped
            end
            ArmyBrains[1].Structures = structures
            ArmyBrains[1].Engineers = engineers

            RosterTick()               -- baseline snapshot
            ArmyBrains[1].Structures = { damaged }  -- the tower is destroyed
            RosterTick()               -- rebuild job + a worker is assigned
        """.replace("REVERSED", order))
        return lua

    def test_pass_digest_and_events_carry_the_engine_tick(self):
        lua = self.scenario()
        lines = trace_of(lua)
        digests = [line for line in lines if "trace-pass" in line]
        self.assertTrue(digests, "every pass must end with a comparable digest")
        for line in digests:
            for field in ("pass=", "tick=", "events=", "h=", "state=", "sh="):
                self.assertIn(field, line)

        events = [line for line in lines if "trace-pass" not in line]
        self.assertTrue(events, "an issued order must be traced")
        kinds = {line.split()[3] for line in events}
        self.assertIn("order", kinds, "the job order is the sim mutation that matters")

        orders = [line for line in events if line.split()[3] == "order"]
        for line in orders:
            self.assertIn("u=", line)
            self.assertIn("t=", line)
            self.assertIn("n=", line)

        # The damaged building is repaired on its own cell by the engineer that
        # was handed the job ...
        repairs = [line for line in orders if " n=repair:" in line]
        self.assertEqual(len(repairs), 1)
        self.assertIn("u=101", repairs[0])
        self.assertIn("t=u501", repairs[0])

        # ... and the destroyed tower is rebuilt on ITS cell: the trace has to
        # name the cell, the job key and the blueprint, not just "an order".
        rebuilds = [line for line in orders if " n=rebuild:" in line]
        self.assertTrue(rebuilds)
        self.assertIn("t=22.0:22.0", rebuilds[0])
        self.assertIn("/ueb9901", rebuilds[0])

    def test_the_same_world_traces_byte_identically_twice(self):
        first = trace_of(self.scenario())
        second = trace_of(self.scenario())
        self.assertEqual(first, second)
        self.assertTrue(first)

    def test_engine_list_order_does_not_change_the_trace(self):
        """The mod's decisions must not depend on GetListOfUnits order.

        If this fails, two clients that enumerate the same units in a different
        order order different things - exactly the silent divergence the trace
        is meant to expose, and a desync on its own.
        """
        forward = trace_of(self.scenario())
        backward = trace_of(self.scenario(reversed_order=True))
        self.assertEqual(forward, backward)

    def test_trace_lines_are_capped_but_the_digest_keeps_going(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 22, 0, 22 }, {})
            engineer = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            for index = 1, 4100 do
                TraceNote("order", engineer, { 22, 0, 22 }, "cap-test")
            end
            ArmyBrains[1].Structures = {}
            RosterTick()
        """)
        lines = trace_of(lua)
        capped = [line for line in lines if "trace-capped" in line]
        self.assertEqual(len(capped), 1, "the cap is announced once")
        cap_lines = [line for line in lines if "cap-test" in line]
        self.assertEqual(len(cap_lines), 4000, "detail lines stop at the cap")
        self.assertTrue(
            [line for line in lines if "trace-pass" in line],
            "the per-pass digest is not capped: it is what localises a desync",
        )

    def test_the_trace_never_reaches_into_sync_or_clocks(self):
        """The trace is evidence only if it is written from Sim state alone."""
        source = SIM_MODULE.read_text()
        start = source.index("-- [DESYNC-TRACE]")
        end = source.index("local function IsMoveCommand(command)")
        core = source[start:end]
        for token in ("Sync.", "os.time", "os.clock", "math.random", "GetSystemTime"):
            self.assertNotIn(token, core)


if __name__ == "__main__":
    unittest.main()
