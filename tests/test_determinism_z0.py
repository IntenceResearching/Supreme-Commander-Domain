"""[DESYNC-FIX Z0] behavioural tests for the self-mod resolution in the SCD hooks.

Runs the real hook files under lupa (Lua 5.1). The same rule was also executed
natively on Lua 5.0 (REPORT.md section 4.1): both array orders pick the copy with
the highest numeric version, and 'supreme_commander_domain_evil_99' is not a copy.
"""
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
SCD_HOOK = (ROOT / "hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")
PROBE_HOOK = (ROOT / "desync-probe/hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")

HOOK_PRELUDE = r"""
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


def mods_lua(entries, order):
    rows = []
    for index in order:
        uid, version, location = entries[index]
        if version is None:
            rows.append('{ uid = "%s", location = "%s" }' % (uid, location))
        else:
            rows.append('{ uid = "%s", version = %d, location = "%s" }' % (uid, version, location))
    return "{ " + ", ".join(rows) + " }"


def run_hook(source, mods):
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(HOOK_PRELUDE)
    lua.execute("__active_mods = " + mods)
    lua.execute(source)
    imported = lua.eval("imported")
    warnings = lua.eval("warnings")
    return ([imported[i + 1] for i in range(len(imported))],
            [warnings[i + 1] for i in range(len(warnings))])


def orders(n):
    forward = list(range(n))
    yield forward
    yield list(reversed(forward))
    yield forward[1:] + forward[:1]


class SelfModResolutionTests(unittest.TestCase):
    def assert_resolves(self, source, prefix_text, entries, expected_location, expected_warns):
        for order in orders(len(entries)):
            imported, warnings = run_hook(source, mods_lua(entries, order))
            self.assertEqual(len(imported), 1, warnings)
            self.assertEqual(imported[0], expected_location + "/lua/sim/%s.lua" % (
                "desync_probe" if prefix_text == "desync" else "domain_visual_prototype"))
            copies = [w for w in warnings if "copies of the" in w]
            self.assertEqual(len(copies), expected_warns, warnings)

    def test_9_versus_50_picks_the_numeric_maximum(self):
        self.assert_resolves(SCD_HOOK, "scd", [
            ("supreme_commander_domain_9", 9, "/mods/a"),
            ("supreme_commander_domain_50", 50, "/mods/b"),
        ], "/mods/b", 1)

    def test_49_versus_50_picks_the_numeric_maximum(self):
        self.assert_resolves(SCD_HOOK, "scd", [
            ("supreme_commander_domain_49", 49, "/mods/a"),
            ("supreme_commander_domain_50", 50, "/mods/b"),
        ], "/mods/b", 1)

    def test_99_versus_126_picks_the_numeric_maximum(self):
        self.assert_resolves(SCD_HOOK, "scd", [
            ("supreme_commander_domain_99", 99, "/mods/a"),
            ("supreme_commander_domain_126", 126, "/mods/b"),
        ], "/mods/b", 1)

    def test_numeric_tail_of_uid_is_used_without_a_version_field(self):
        self.assert_resolves(SCD_HOOK, "scd", [
            ("supreme_commander_domain_9", None, "/mods/a"),
            ("supreme_commander_domain_50", None, "/mods/b"),
        ], "/mods/b", 1)

    def test_a_left_prefix_uid_is_not_a_copy(self):
        # Boundary check from the spec: 'supreme_commander_domain_evil_99' is not
        # a copy of the mod, so the real copy is the only one and no WARN fires.
        imported, warnings = run_hook(SCD_HOOK, mods_lua([
            ("supreme_commander_domain_evil_99", 99, "/mods/evil"),
            ("supreme_commander_domain_72", 72, "/mods/real"),
        ], [0, 1]))
        self.assertEqual(imported, ["/mods/real/lua/sim/domain_visual_prototype.lua"])
        self.assertEqual([w for w in warnings if "copies of the" in w], [])

    def test_single_copy_has_no_warning(self):
        self.assert_resolves(SCD_HOOK, "scd", [
            ("supreme_commander_domain_72", 72, "/mods/only"),
        ], "/mods/only", 0)

    def test_no_copy_imports_nothing(self):
        imported, warnings = run_hook(SCD_HOOK, mods_lua([
            ("platoon_squad_generator_188", 188, "/mods/p"),
        ], [0]))
        self.assertEqual(imported, [])
        self.assertEqual([w for w in warnings if "copies of the" in w], [])

    def test_equal_uid_and_version_warns_once_and_imports_one_copy(self):
        # Spec: after uid there is no further comparison (location is a path and
        # machine-dependent). Which of two identical uids wins is therefore not
        # defined by this rule; the test only checks the warning and one import.
        for order in orders(2):
            imported, warnings = run_hook(SCD_HOOK, mods_lua([
                ("supreme_commander_domain_72", 72, "/mods/a"),
                ("supreme_commander_domain_72", 72, "/mods/b"),
            ], order))
            self.assertEqual(len(imported), 1)
            self.assertEqual(len([w for w in warnings if "copies of the" in w]), 1)

    def test_probe_hook_uses_the_same_rule(self):
        probe = [("desync_probe_3", 3, "/mods/p3"), ("desync_probe_12", 12, "/mods/p12")]
        for order in orders(2):
            imported, warnings = run_hook(PROBE_HOOK, mods_lua(probe, order))
            self.assertEqual(imported, ["/mods/p12/lua/sim/desync_probe.lua"])
            self.assertEqual(len([w for w in warnings if "copies of the probe" in w]), 1)

if __name__ == "__main__":
    unittest.main()
