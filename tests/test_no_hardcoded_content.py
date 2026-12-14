"""v57: nothing in the mod may name a vanilla unit, so modded content works too.

The mod is supposed to be blueprint-driven: what an engineer can build comes from
`Unit:CanBuild`, what a factory is comes from the `FACTORY` category, what an
upgrade chain is comes from `General.UpgradesFrom` / `UpgradesTo`, and which
faction an army has comes from `ArmyBrains[owner].FactionCategory` or
`/lua/factions.lua`. A hardcoded unit id (or a hardcoded faction name used as a
gate) would silently stop working the moment a mod adds, renames or replaces a
unit - exactly the class of bug a field log cannot show you.
"""
import re
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
MOD_LUA = sorted(ROOT.glob("lua/**/*.lua")) + sorted(ROOT.glob("hook/**/*.lua"))

# FAF blueprint ids are three letters and four digits: ueb1101, uel0101, xeb2306.
BLUEPRINT_ID = re.compile(r'"([a-z]{3}[0-9]{4})"')

# Anything that would only work for the vanilla four factions if used as a gate.
FACTION_LITERALS = ("UEF", "AEON", "CYBRAN", "SERAPHIM")


def code_of(path):
    for number, line in enumerate(path.read_text().splitlines(), start=1):
        yield number, line.split("--")[0]


class NoHardcodedContentTests(unittest.TestCase):
    def test_no_unit_blueprint_id_appears_in_mod_code(self):
        offenders = []
        for path in MOD_LUA:
            for number, code in code_of(path):
                for match in BLUEPRINT_ID.findall(code):
                    offenders.append("%s:%d names %s" % (path.relative_to(ROOT), number, match))
        self.assertEqual(offenders, [],
                         "the mod must be blueprint-driven, never unit-driven:\n"
                         + "\n".join(offenders))

    def test_build_capability_comes_from_the_engine(self):
        source = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()
        self.assertIn("unit:CanBuild(blueprintId)", source,
                      "what an engineer may build is the engine's answer, not a table")
        self.assertIn("structure:CanBuild(candidate)", source,
                      "the upgrade rung is chosen by the engine too")

    def test_a_factory_and_a_chain_are_recognised_from_blueprint_data(self):
        source = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()
        self.assertIn('hash["FACTORY"]', source)
        self.assertIn('list[index] == "FACTORY"', source)
        self.assertIn("general.UpgradesFrom or general.UpgradesFromBase", source)
        self.assertIn("general.UpgradesTo", source)

    def test_an_army_faction_is_read_from_data_with_a_fallback_last(self):
        source = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()
        # The data-driven sources come first...
        self.assertIn("brain.FactionCategory", source)
        self.assertIn('import, "/lua/factions.lua"', source)
        # ...and the vanilla table is only a fallback after them.
        self.assertLess(source.index("brain.FactionCategory"),
                        source.index("if DefaultFactionByIndex[idx] then"),
                        "the hardcoded faction table must stay a last resort")
        # A faction name is never used as a gate: it only scores a candidate.
        self.assertIn("ScoreRecruitCandidate(unit, armyFaction, domainBlueprints)", source)


if __name__ == "__main__":
    unittest.main()
