"""v19 regression tests: a single scan failure must never stop the mod again.

game_28256065 proved the failure mode: one unguarded ``table index is nil``
inside ``AssignJobWorker`` escaped ``RosterTickSlice``, killed the forked
``MonitorRoster`` thread at 00:14 and left domains 2 and 4-12 without a single
rebuild or engineer for the rest of the match (the sync channel went silent too,
so the HUD froze at the four domains it had shown).

The failure is injected through the one per-domain path that is a plain table
write (the Sync publish that follows auto-recruit), which is exactly the same
class of failure as the v18 memo write: no engine call, so no inner pcall.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


ROOT = Path(__file__).resolve().parents[1]
SIM_PATH = ROOT / "lua/sim/domain_visual_prototype.lua"

RECT_TEMPLATE = """
local rectangle%s = {
    { %d, 0, %d }, { %d, 0, %d }, { %d, 0, %d }, { %d, 0, %d },
}
sourceArmy = %d
Create({ Active = true, Polygon = rectangle%s })
sourceArmy = 1
"""

ARMY_ONE_DOMAIN = RECT_TEMPLATE % ("A", 10, 10, 30, 10, 30, 30, 10, 30, 1, "A")
ARMY_TWO_DOMAIN = RECT_TEMPLATE % ("B", 40, 40, 60, 40, 60, 60, 40, 60, 2, "B")


class ScanResilienceTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_one_failing_domain_does_not_stop_the_rest_of_the_pass(self):
        lua = self.runtime()
        lua.execute(ARMY_ONE_DOMAIN)
        lua.execute(ARMY_TWO_DOMAIN)
        lua.execute(r"""
            -- Army 1: one engineer already inside the rectangle, so the next
            -- slice auto-recruits it and then publishes the staffing change.
            ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }
            -- Army 2: a damaged structure that only needs the job engine.
            ArmyBrains[2].Structures = { makeStructure({ 45, 0, 45 }, { Army = 2, Hp = 50 }) }

            -- Poison the publish path: a plain table write that no inner pcall
            -- covers, like the v18 pass-memo write.
            Sync.FafBaseDomainsE2 = "not a table"

            local before = GetJobsMetrics().Errors
            RosterTickSlice(0)   -- army 1 domain, fails inside its own pcall
            RosterTickSlice(5)   -- army 2 domain, same pass

            local metrics = GetJobsMetrics()
            assert(metrics.Errors == before + 1,
                "exactly the failing domain is counted, got " .. tostring(metrics.Errors))
            assert(metrics.RepairCreated >= 1,
                "the second domain must still run in the same pass")
            local created = false
            for _, message in pairs(logs) do
                if string.find(message, "created for domain 2", 1, true) then
                    created = true
                end
            end
            assert(created, "the healthy domain published its job after the failure")

            local logged = false
            for _, message in pairs(logs) do
                if string.find(message, "contained", 1, true) then
                    logged = true
                end
            end
            assert(logged, "a contained failure must be logged once")
        """)

    def test_monitor_thread_keeps_looping_after_a_contained_failure(self):
        lua = self.runtime()
        lua.execute(ARMY_ONE_DOMAIN)
        lua.execute(r"""
            ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }
            Sync.FafBaseDomainsE2 = "not a table"

            -- Replace the engine wait with a sentinel: reaching it means the
            -- monitor survived the failing slice and asked for another one.
            -- In v18 the first failure unwound this loop for good.
            local waits = 0
            WaitTicks = function(ticks)
                waits = waits + 1
                if waits >= 3 then
                    error("stop-monitor-loop")
                end
            end

            assert(table.getn(threads) == 1, "Create must fork the roster monitor")
            local ok, err = pcall(threads[1])
            assert(not ok, "the sentinel unwinds the loop")
            assert(string.find(tostring(err), "stop-monitor-loop", 1, true) ~= nil)
            assert(waits == 3, "the monitor kept scanning after the failure")
            assert(GetJobsMetrics().Errors >= 1)
        """)

    def test_scan_guards_are_present(self):
        """Source guards for the exact v19 defects (cheap, but they pin the fix)."""
        source = SIM_PATH.read_text()
        # A nil unit must be rejected before it can key the pass memo.
        self.assertIn('if unit == nil then\n        return false, "unit is unavailable"', source)
        # The probe window must stop at the end of the candidate list.
        self.assertIn("while probes < K.MaxPathProbesPerJob and offset + step < total do", source)
        self.assertNotIn("while probes < K.MaxPathProbesPerJob and step < total do", source)
        # The monitor contains slices, contains domains, and restarts itself.
        self.assertIn("local ok, err = pcall(RosterTickSlice, sliceIndex)", source)
        self.assertIn('("domain " .. tostring(domain.Id) .. " scan")', source)
        self.assertIn("RosterWatch.StaleTicks", source)
        # v34: the scan thread must bow out of a dead simulation instead of
        # reading the Sim clock and units of a torn-down match (game_28259025).
        self.assertIn("RosterWatch.StopForTeardown()", source)
        self.assertIn('RosterWatch.ReadRawGlobal("GetGameTick")', source)

    def test_the_monitor_bows_out_when_the_simulation_is_gone(self):
        """game_28259025 (v32): the match ended at 00:37:20, the engine dropped
        ``GameTick`` and every unit of the torn-down simulation, and our forked
        scan kept going: 111 "access to nonexistent global variable GameTick"
        reports and 137 GetHealth errors later the client ended in a crash
        report while the other player's log stopped cleanly at "Run time".
        """
        lua = self.runtime()
        lua.execute(r"""
            ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }

            -- The match is running: the tick reads fine and Create forks the
            -- scan thread with a live heartbeat.
            MockTick = 5000
            EngineClockUp()
            Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
            assert(table.getn(threads) == 1, "Create must fork the roster monitor")

            -- The match ends: the engine drops the Sim API with the simulation,
            -- and a plain read of it raises under strict globals exactly like v32 did.
            EngineClockDown()
            local strictReads = 0
            setmetatable(_G, { __index = function(_, key)
                if key == "GetGameTick" then
                    strictReads = strictReads + 1
                    error('access to nonexistent global variable "GetGameTick"')
                end
            end })

            local waits = 0
            WaitTicks = function()
                waits = waits + 1
                if waits > 20 then
                    error("still scanning a dead simulation")
                end
            end

            local ok, err = pcall(threads[1])
            assert(ok, "the monitor must bow out cleanly, got " .. tostring(err))
            assert(waits == 5,
                "five dead slices, then the sixth stops the loop, got " .. tostring(waits))
            assert(strictReads <= 1,
                "at most one strict-global raise per teardown, got " .. tostring(strictReads))

            local noted = false
            for _, message in pairs(logs) do
                if string.find(message, "simulation ended", 1, true) then
                    noted = true
                end
            end
            assert(noted, "the stop is written to the log once")

            -- Nothing may fork a new scan thread for a dead simulation.
            local before = table.getn(threads)
            Create({ Polygon = { { 40, 0, 40 }, { 50, 0, 40 }, { 50, 0, 50 }, { 40, 0, 50 } } })
            assert(table.getn(threads) == before,
                "a dead simulation must not get another scan thread")
        """)

    def test_a_readable_tick_re_arms_the_monitor(self):
        """A stop that was not a teardown (save/load, restarting sim) heals on
        the next user action instead of leaving the base unmaintained."""
        lua = self.runtime()
        lua.execute(r"""
            MockTick = 100
            EngineClockUp()
            Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
            assert(table.getn(threads) == 1, "Create must fork the roster monitor")

            EngineClockDown()
            WaitTicks = function() end
            Create({ Polygon = { { 40, 0, 40 }, { 50, 0, 40 }, { 50, 0, 50 }, { 40, 0, 50 } } })
            assert(table.getn(threads) == 1, "a dead simulation is not restarted")

            -- The simulation is back (the stop was a false alarm).
            MockTick = 700
            EngineClockUp()
            Create({ Polygon = { { 90, 0, 90 }, { 99, 0, 90 }, { 99, 0, 99 }, { 90, 0, 99 } } })
            assert(table.getn(threads) == 2, "a readable tick forks the monitor again")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
