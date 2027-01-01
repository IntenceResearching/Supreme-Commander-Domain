"""v75: the trace of a lost factory's production queue, and the Sim clock paths.

These are the lines that turn the user's suspicion ("different clients restore
the orders differently") into something checkable in two logs:

  queue-take   - what this client remembered when it saw the running factory
  queue-decide - the bridge answer + the remembered plan before reissuing
  queue-skip   - a refused restore (not a factory / PSG owns the queue / no API)
  queue        - how many orders were reissued, and the exact plan

Game 238023/28353737 had none of these at all: the old `GameTick` read aborted
`LOG(string.format(...))` before a line was written, which also made every
`tick=-1`. The clock tests below pin all three sources: GetGameTick(),
GetGameTimeSeconds()*10, and a quiet -1.
"""
import unittest

import test_psg_bridge as psg


def lines_of(lua):
    text = lua.eval("table.concat(logs, string.char(10))")
    return [line for line in text.splitlines() if "[DESYNC-TRACE]" in line]


class QueueTraceTests(unittest.TestCase):
    def runtime(self, psg_bridge=True):
        return psg.BridgeTests().runtime(psg=psg_bridge)

    def test_capture_and_restore_write_comparable_decisions(self):
        lua = self.runtime()
        lua.execute("""
            psgInGroup, psgQueue = false, false
            Cycle()
        """)
        lines = lines_of(lua)
        self.assertTrue(any(" queue-take u=" in l and "uel0201x1" in l for l in lines),
                        "the queue is written down when first seen")
        self.assertTrue(any(" queue-decide u=" in l and "psg=-/- uel0201x1" in l for l in lines),
                        "the bridge answer and plan are written before reissuing")
        self.assertTrue(any(" queue u=" in l and "n=1/uel0201x1" in l for l in lines),
                        "the reissued plan is written with the order count")
        self.assertFalse(any(" queue-skip " in l for l in lines))
        # Every line has the uniform header consumers split on.
        for line in lines:
            parts = line.split()
            self.assertEqual(parts[0], "[DESYNC-TRACE]")
            tick_index = 3 if parts[1] == "trace-pass" else 2
            self.assertTrue(parts[tick_index - 1].startswith("pass="), line)
            self.assertTrue(parts[tick_index].startswith("tick="), line)

    def test_psg_owns_the_queue_is_a_traced_skip(self):
        lua = self.runtime()
        lua.execute("Cycle()")
        lines = lines_of(lua)
        self.assertTrue(any(" queue-skip u=" in l and "psg-owns uel0201x1" in l for l in lines))
        self.assertFalse(any(" queue-decide " in l or " queue u=" in l for l in lines))

    def test_a_non_factory_target_is_a_traced_skip(self):
        lua = self.runtime(psg_bridge=False)
        # The restored target reports a non-factory blueprint while the old
        # factory's queue was captured from a real one.
        lua.execute("""
            psgInGroup, psgQueue = false, false
            restoredBlueprint = { BlueprintId = "uab0102", Categories = {} }
            Cycle()
        """)
        lines = lines_of(lua)
        self.assertTrue(any(" queue-skip u=" in l and "not-factory uel0201x1" in l for l in lines),
                        "the reason for refusing the restore is in the log")
        self.assertFalse(any(" queue u=" in l for l in lines))


class TraceClockPathsTests(unittest.TestCase):
    def runtime(self):
        return psg.BridgeTests().runtime(psg=False)

    def test_get_game_tick(self):
        lua = self.runtime()
        lua.execute("""
            GetGameTick = function() return 4321 end
            MockTick = 4321
            state = GetTraceState()
        """)
        self.assertEqual(lua.eval("state.Tick"), 4321)
        self.assertEqual(lua.eval("state.TickSource"), "tick")
        self.assertTrue(any("clock u=- t=- n=tick" in l and "tick=4321" in l
                            for l in lines_of(lua)))

    def test_get_game_time_seconds_fallback_is_scaled_to_ticks(self):
        lua = self.runtime()
        lua.execute("""
            GetGameTick = nil
            GetGameTimeSeconds = function() return 42.7 end
            state = GetTraceState()
        """)
        self.assertEqual(lua.eval("state.Tick"), 427)
        self.assertEqual(lua.eval("state.TickSource"), "seconds")
        self.assertTrue(any("clock u=- t=- n=seconds" in l and "tick=427" in l
                            for l in lines_of(lua)))

    def test_no_clock_is_a_quiet_minus_one(self):
        lua = self.runtime()
        lua.execute("""
            GetGameTick = nil
            GetGameTimeSeconds = nil
            state = GetTraceState()
        """)
        self.assertEqual(lua.eval("state.Tick"), -1)
        self.assertEqual(lua.eval("state.TickSource"), "none")
        self.assertTrue(any("clock u=- t=- n=none" in l and "tick=-1" in l
                            for l in lines_of(lua)))
        self.assertNotIn("nonexistent global variable", lua.eval("table.concat(logs, string.char(10))"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
