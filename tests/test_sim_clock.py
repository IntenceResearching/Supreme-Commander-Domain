"""v75: the Sim clock. `GameTick` does not exist in Sim at all.

Why this file exists. The first v74 log (game 238023/28353737) answered the
question the whole trace was built for and exposed a defect in it: **every** one
of the 1742 `[DESYNC-TRACE]` lines carried `tick=-1`, and the engine logged

    access to nonexistent global variable "GameTick"

once for the mod and once for Desync Probe. FAF's own engine description
(engine/Sim.lua) is unambiguous:

    GetGameTick() - "Returns the current game tick, ... Sim only: the UI uses
    GameTick"

So the trace, the roster watchdog (v19/v34) and the probe all read a global that
only exists in the UI. The watchdog consequence is not cosmetic: `LastTick`
stayed 0, so the "the simulation is gone" detector never counted a miss and the
"the scan thread died" watchdog never compared two ticks - both were dead code
in every game played so far.

These tests pin the Sim clock: it is read through the Sim API, it is never read
through the UI-only global, and an absent clock is a quiet `-1`, not an engine
error.
"""
from pathlib import Path
import re
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, RECT, SIM_SOURCE


ROOT = Path(__file__).resolve().parents[1]
SIM_PATH = ROOT / "lua/sim/domain_visual_prototype.lua"
PROBE_PATH = ROOT / "desync-probe/lua/sim/desync_probe.lua"


def code_only(text):
    """Strip Lua comments; strings stay, so `"GetGameTick"` is still visible."""
    text = re.sub(r"--\[\[.*?\]\]", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


class SimClockSourceTests(unittest.TestCase):
    def test_the_mod_never_reads_the_ui_only_global(self):
        code = code_only(SIM_PATH.read_text(encoding="utf-8"))
        offenders = [match.group(0) for match in re.finditer(r"(?<![A-Za-z0-9_])GameTick\b", code)]
        self.assertEqual(offenders, [], "Sim code must use GetGameTick(), not GameTick")

    def test_the_probe_never_reads_the_ui_only_global(self):
        code = code_only(PROBE_PATH.read_text(encoding="utf-8"))
        offenders = [match.group(0) for match in re.finditer(r"(?<![A-Za-z0-9_])GameTick\b", code)]
        self.assertEqual(offenders, [], "the probe must use GetGameTick(), not GameTick")

    def test_the_watchdog_reads_the_sim_api(self):
        source = SIM_PATH.read_text(encoding="utf-8")
        self.assertIn('RosterWatch.ReadRawGlobal("GetGameTick")', source)
        # The old, always-nil read is gone from the reader itself.
        reader = source[source.index("RosterWatch.ReadTick = function()"):]
        reader = reader[:reader.index("\nend\n")]
        self.assertNotIn('"GameTick"', reader)

    def test_the_probe_reports_its_own_format_version(self):
        source = PROBE_PATH.read_text(encoding="utf-8")
        self.assertIn("local FingerprintVersion = 5", source)


class SimClockRuntimeTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_traced_event_carries_the_sim_tick(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            MockTick = 4321
            EngineClockUp()
            tower = makeStructure({ 22, 0, 22 }, {})
            engineer = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            TraceNote("order", engineer, { 22, 0, 22 }, "clock-test")
        """)
        lines = [line for line in lua.eval("table.concat(logs, string.char(10))").splitlines()
                 if "[DESYNC-TRACE]" in line]
        clock = [line for line in lines if " clock " in line]
        self.assertEqual(len(clock), 1, "the clock is announced once")
        self.assertIn("n=tick", clock[0])

        traced = [line for line in lines if "clock-test" in line]
        self.assertTrue(traced)
        self.assertIn("tick=4321", traced[0], "the tick is the Sim tick, not -1")

    def test_an_absent_clock_is_a_quiet_minus_one(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 22, 0, 22 }, {})
            engineer = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            EngineClockDown()
            RosterTick()
            TraceNote("order", engineer, { 22, 0, 22 }, "no-clock")
        """)
        text = lua.eval("table.concat(logs, string.char(10))")
        traced = [line for line in text.splitlines() if "no-clock" in line]
        self.assertTrue(traced)
        self.assertIn("tick=-1", traced[0])

    def test_an_absent_clock_does_not_raise_into_the_engine_log(self):
        """A missing clock must cost one quiet -1, never a strict-global error.

        Game 28259025 logged 111 `access to nonexistent global variable` lines
        this way; game 28353737 logged one per mod. Both are gone with the Sim
        API.
        """
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 22, 0, 22 }, {})
            engineer = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }
            RosterTick()
            EngineClockDown()
            for _ = 1, 3 do RosterTick() end
        """)
        text = lua.eval("table.concat(logs, string.char(10))")
        self.assertNotIn("nonexistent global variable", text)
        self.assertNotIn("simulation ended", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
