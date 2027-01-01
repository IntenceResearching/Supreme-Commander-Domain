"""[DESYNC-FIX Z1/Z2/Z4] regression tests for the SCD sim determinism pass.

* Z4 behavioural (lupa, Lua 5.1 - NOT the engine Lua 5.0): a failure on roster
  slice 3 is contained: one bounded WARN with tick=, addresses sanitized,
  Errors +1, the slice is not retried.
* Z1/Z2 source acceptance (grep criteria of PROMPT-CODE-CHANGES.md, not a proof).
Not covered: behavioural outcomes of the Z1 comparators and the 14-job Z2 set
(T3, T4). Those comparators are local functions of the sim file.
"""
import re
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE

ROOT = Path(__file__).resolve().parents[1]
SIM = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text(encoding="utf-8")


class ContainedRosterFailureTests(unittest.TestCase):
    """T6 (Z4): a failure on slice 3 is contained and logged once with tick=."""

    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_slice_three_failure_is_logged_once_with_tick_and_not_retried(self):
        lua = self.runtime()
        lua.execute(r"""
            -- The Sim clock is set BEFORE Create: the monitor's first slice
            -- records a heartbeat, and a clock that jumps afterwards is exactly
            -- what the watchdog reports (game 28353737 could not report it at all).
            MockTick = 4242
            EngineClockUp()
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }
            local calls = {}
            local realSlice = RosterTickSlice
            RosterTickSlice = function(index)
                table.insert(calls, index)
                if index == 3 then
                    error("boom at 0x1234abcd")
                end
                return realSlice(index)
            end

            local waits = 0
            WaitTicks = function(ticks)
                waits = waits + 1
                if waits >= 10 then
                    error("stop-monitor-loop")
                end
            end

            local before = GetJobsMetrics().Errors
            assert(table.getn(threads) == 1, "Create must fork the roster monitor")
            local ok = pcall(threads[1])
            assert(not ok, "the sentinel unwinds the loop after one pass")

            local threeCount = 0
            for _, index in ipairs(calls) do
                if index == 3 then threeCount = threeCount + 1 end
            end
            assert(threeCount == 1, "slice 3 is not retried, got " .. threeCount)
            assert(GetJobsMetrics().Errors == before + 1,
                "Errors +1 for the single failing slice")

            local contained = {}
            for _, message in ipairs(logs or {}) do
                if string.find(message, "contained", 1, true) then
                    table.insert(contained, message)
                end
            end
            assert(table.getn(contained) == 1, "exactly one contained WARN, got " .. table.getn(contained))
            assert(string.find(contained[1], "tick=4242", 1, true), contained[1])
            assert(string.find(contained[1], "0xADDR", 1, true), contained[1])
            assert(not string.find(contained[1], "0x1234abcd", 1, true), contained[1])
        """)


class SimSourceAcceptanceTests(unittest.TestCase):
    """Grep-level acceptance criteria from PROMPT-CODE-CHANGES.md (not a proof)."""

    def test_no_tostring_inside_table_sort_comparators(self):
        # Scan every table.sort(...) block and reject tostring(...) in its comparator.
        for match in re.finditer(r"table\.sort\(", SIM):
            block = SIM[match.start():match.start() + 900]
            end = block.find("\n    end)")
            comparator = block if end < 0 else block[:end]
            self.assertIsNone(re.search(r"tostring\(a", comparator), comparator[:200])

    def test_recruit_open_orders_before_truncation_by_the_spec_chain(self):
        block = SIM[SIM.index("function RecruitWork.Open(domain)"):]
        block = block[:block.index("\nend\n", block.index("while table.getn(list) > JobCap"))]
        self.assertIn("local pa, pb = a.Job.Pos, b.Job.Pos", block)
        self.assertIn("return a.Key < b.Key", block)
        self.assertLess(block.index("table.sort(list"), block.index("while table.getn(list) > JobCap"))

if __name__ == "__main__":
    unittest.main()
