"""v71: a domain belongs to the army the player is looking at, not to the army
the client was born with.

Switching through the cheat menu changes the focus army, but the command source
(the client's own army) stays the same. The UI now sends the focus army with each
request; the sim takes it only when the engine allows that army
(OkayToMessWithArmy). Without a requested army the command source is used as before.
"""
from lupa.lua51 import LuaRuntime
import unittest

import test_domain_jobs
from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


RECT = """{ Active = true, Polygon = {
    { 10, 0, 10 }, { 50, 0, 10 }, { 50, 0, 50 }, { 10, 0, 50 },
} }"""


class FocusArmyOwnerTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_a_domain_requested_for_the_focus_army_belongs_to_that_army(self):
        lua = self.runtime()
        lua.execute("sourceArmy = 1\nCreate(" + RECT[:-1] + ", Army = 2 })\n")
        lua.execute(r"""
            local events = Sync.FafBaseDomainsE2 or {}
            assert(table.getn(events) >= 1, "a domain was created")
            local last = events[table.getn(events)]
            assert(last.Domain.Owner == 2, "owner is the focus army, got " .. tostring(last.Domain.Owner))
        """)

    def test_a_domain_without_a_requested_army_keeps_the_command_source(self):
        lua = self.runtime()
        lua.execute("sourceArmy = 1\nCreate(" + RECT + ")\n")
        lua.execute(r"""
            local events = Sync.FafBaseDomainsE2 or {}
            assert(table.getn(events) >= 1, "a domain was created")
            assert(events[table.getn(events)].Domain.Owner == 1, "owner is the command source")
        """)

    def test_an_army_the_engine_does_not_allow_gets_no_domain(self):
        lua = self.runtime()
        lua.execute("sourceArmy = 1\nCreate(" + RECT[:-1] + ", Army = 5 })\n")
        lua.execute(r"""
            assert(Sync.FafBaseDomainsE2 == nil or table.getn(Sync.FafBaseDomainsE2) == 0,
                "no domain for a disallowed army")
        """)


if __name__ == "__main__":
    unittest.main()
