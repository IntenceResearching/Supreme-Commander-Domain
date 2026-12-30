"""[DESYNC-FIX Z0/Z1/Z2/Z4] regression tests for the determinism pass.

Z0 (self-mod resolution): with two enabled copies of the mod, every client must
pick the same copy no matter the order of ``__active_mods``. The selection is
the highest numeric version, never the lexicographic maximum of the uid
(``_9`` < ``_50``, ``_99`` < ``_126``). Exactly one WARN line is written.

Z1/Z2/Z4 are checked on the sim source: no ``tostring(entity)`` tie-breaks,
``RecruitWork.Open`` sorts with a unique key before truncation, and the
contained roster failure carries ``tick=``.
Not run in game; see REPORT.md section 4.
"""
import re
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
SCD_HOOK = (ROOT / "hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")
PROBE_HOOK = (ROOT / "desync-probe/hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")
SIM = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text(encoding="utf-8")

PRELUDE = r"""
warnings = {}
WARN = function(message) table.insert(warnings, message) end
Callbacks = {}
imported = {}
import = function(path)
    table.insert(imported, path)
    return { Create = function() end, AssignSelectionToDomain = function() end,
             ToggleDomainActivityAt = function() end }
end
"""


def run_hook(source, mods, prefix_probe=False):
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(PRELUDE)
    lua.execute("__active_mods = " + mods)
    lua.execute(source)
    imported = lua.eval("imported")
    warnings = lua.eval("warnings")
    return [imported[i + 1] for i in range(len(imported))], [warnings[i + 1] for i in range(len(warnings))]


def mods_lua(entries):
    rows = []
    for uid, version, location in entries:
        rows.append('{ uid = "%s", version = %s, location = "%s" }' % (uid, version, location))
    return "{ " + ", ".join(rows) + " }"


class SelfModResolutionTests(unittest.TestCase):
    def assertPicks(self, entries, expected_location, source=SCD_HOOK, expect_warn=True):
        orders = [entries, list(reversed(entries)), entries[1:] + entries[:1]]
        for order in orders:
            imported, warnings = run_hook(source, mods_lua(order))
            self.assertTrue(imported, "hook did not import the mod")
            self.assertEqual(imported[0], expected_location + "/lua/sim/domain_visual_prototype.lua")
            copies = [w for w in warnings if "copies of the mod" in w]
            self.assertEqual(len(copies), 1 if expect_warn else 0, warnings)

    def test_numeric_not_lexicographic_9_vs_50(self):
        self.assertPicks(
            [("supreme_commander_domain_9", 9, "/mods/a"), ("supreme_commander_domain_50", 50, "/mods/b")],
            "/mods/b",
        )

    def test_numeric_not_lexicographic_99_vs_126(self):
        self.assertPicks(
            [("supreme_commander_domain_99", 99, "/mods/a"), ("supreme_commander_domain_126", 126, "/mods/b")],
            "/mods/b",
        )

    def test_version_falls_back_to_uid_suffix(self):
        # No version field: the numeric uid tail decides, still not the string max.
        entries = [("supreme_commander_domain_9", None, "/mods/a"),
                   ("supreme_commander_domain_50", None, "/mods/b")]
        lua_mods = "{ " + ", ".join(
            '{ uid = "%s", location = "%s" }' % (uid, loc) for uid, _, loc in entries
        ) + " }"
        for source_mods in (lua_mods, "{ " + ", ".join(reversed(
                ['{ uid = "%s", location = "%s" }' % (uid, loc) for uid, _, loc in entries])) + " }"):
            imported, warnings = run_hook(SCD_HOOK, source_mods)
            self.assertEqual(imported[0], "/mods/b/lua/sim/domain_visual_prototype.lua")
            self.assertEqual(len([w for w in warnings if "copies of the mod" in w]), 1)

    def test_single_copy_has_no_warning(self):
        self.assertPicks([("supreme_commander_domain_72", 72, "/mods/only")], "/mods/only", expect_warn=False)

    def test_no_copy_imports_nothing(self):
        imported, warnings = run_hook(SCD_HOOK, mods_lua([("platoon_squad_generator_188", 188, "/mods/p")]))
        self.assertEqual(imported, [])
        # The pre-existing "mod location not found" line stays; no copy warning.
        self.assertEqual([w for w in warnings if "copies of the mod" in w], [])

    def test_probe_hook_uses_the_same_rule(self):
        probe = [("desync_probe_3", 3, "/mods/p3"), ("desync_probe_12", 12, "/mods/p12")]
        for order in (probe, list(reversed(probe))):
            imported, warnings = run_hook(PROBE_HOOK, mods_lua(order))
            self.assertEqual(imported[0], "/mods/p12/lua/sim/desync_probe.lua")
            self.assertEqual(len([w for w in warnings if "copies of the probe" in w]), 1)


class SimSourceRegressionTests(unittest.TestCase):
    def test_no_tostring_entity_tie_break_left(self):
        self.assertNotIn("tostring(a.Unit) < tostring(b.Unit)", SIM)
        self.assertNotIn("tostring(a) < tostring(b)", SIM)

    def test_entity_order_helper_is_used_at_every_site(self):
        self.assertEqual(len(re.findall(r"EntityIdLess\(", SIM)), 5)  # 1 definition + 4 comparators

    def test_recruit_open_sorts_by_unique_key_before_truncation(self):
        block = SIM[SIM.index("function RecruitWork.Open(domain)"):]
        block = block[:block.index("\nend\n", block.index("while table.getn(list) > JobCap"))]
        self.assertIn("Key = tostring(key)", block)
        self.assertIn("return a.Key < b.Key", block)
        self.assertLess(block.index("table.sort(list"), block.index("while table.getn(list) > JobCap"))

    def test_roster_failure_line_has_tick(self):
        self.assertIn("(contained) tick=%s", SIM)


if __name__ == "__main__":
    unittest.main()
