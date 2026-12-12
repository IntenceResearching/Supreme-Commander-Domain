"""Тесты единого определителя десинка.

Синтетические логи: две машины одной игры, где отличается и порядок загрузки
сим-модов, и порядок применения одного blueprint. Никакого нашего мода в тестах
нет — этим и проверяется, что определитель универсальный.
"""

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))

import desync_verdict  # noqa: E402


ORDER = """info: Active game mods for blueprint loading:
info:         "Alpha"                         v1 (uid-alpha)          by A
info:         "Bravo"                         v2 (uid-bravo)          by B
info:         "Our Mod"                       v3 (uid-ours)           by us
"""


def write_log(path, *, beat=None, hash0=None, order=None, chains=None, uid_text=None):
    lines = []
    for entry in order or []:
        lines.append(
            'info:         "{}" v1 ({}) by someone'.format(entry, entry)
        )
    if order:
        lines.insert(0, "info: Active game mods for blueprint loading:")
    if uid_text:
        lines.append("GpgNetSend\tGameMods\tuids\t{}".format(uid_text))
    for target, chain in (chains or {}).items():
        for mod in chain:
            if mod == "FAF(schook)":
                lines.append("info: Hooked {} with /schook{}".format(target, target))
            else:
                lines.append("info: Hooked {} with /mods/{}/hook{}".format(target, mod, target))
    if beat is not None:
        lines.append("warning: Desync at beat {} tick 1.0".format(beat))
        lines.append(
            "warning: Checksum for beat 0 mismatched: {} (sim) != {} (peer).".format(hash0[0], hash0[1])
        )
    Path(path).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


class VerdictTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def path(self, name):
        return os.path.join(self.dir.name, name)

    def run_verdict(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = desync_verdict.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def test_same_game_order_divergence_names_culprits(self):
        first = write_log(
            self.path("game_100.log"),
            beat=1,
            hash0=("aaaa", "bbbb"),
            order=None,
            chains={"/units/x/x_unit.bp": ["alpha", "bravo"], "/lua/sim/unit.lua": ["bravo", "alpha"]},
        )
        second = write_log(
            self.path("game_100b.log"),
            beat=1,
            hash0=("aaaa", "cccc"),
            order=None,
            chains={"/units/x/x_unit.bp": ["bravo", "alpha"], "/lua/sim/unit.lua": ["alpha", "bravo"]},
        )
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("десинк: beat 1", out)
        self.assertIn("разошлось ДО первых приказов", out)
        self.assertIn("применены в разном порядке", out)
        self.assertIn("[bp] /units/x/x_unit.bp", out)
        self.assertIn("alpha, bravo", out)
        self.assertIn("строки Hooked у клиентов", out)

    def test_no_desync_has_no_culprit(self):
        first = write_log(self.path("game_200.log"), chains={"/lua/sim/unit.lua": ["alpha"]})
        second = write_log(self.path("game_200b.log"), chains={"/lua/sim/unit.lua": ["alpha"]})
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("десинка в логах нет", out)
        self.assertIn("ВИНОВНИК НЕ НАЗВАН", out)

    def test_identical_chains_are_not_conflicts(self):
        chains = {"/lua/sim/unit.lua": ["alpha", "bravo"]}
        first = write_log(self.path("game_300.log"), beat=40, hash0=("aa", "bb"), chains=chains)
        second = write_log(self.path("game_300b.log"), beat=40, hash0=("aa", "bb"), chains=chains)
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertNotIn("применены в разном порядке", out)
        self.assertIn("ВИНОВНИК НЕ НАЗВАН", out)

    def test_order_block_difference_is_reported(self):
        first = write_log(self.path("game_400.log"), beat=2, hash0=("aa", "bb"), order=["uid-alpha", "uid-bravo"])
        second = write_log(self.path("game_400b.log"), beat=2, hash0=("aa", "bb"), order=["uid-bravo", "uid-alpha"])
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("порядок загрузки сим-модов РАЗНЫЙ", out)
        self.assertIn("uid-alpha 1→2", out)

    def test_duplicate_hooks_are_collapsed(self):
        first = write_log(self.path("game_500.log"), chains={"/lua/sim/unit.lua": ["alpha", "alpha", "bravo"]})
        second = write_log(self.path("game_500b.log"), chains={"/lua/sim/unit.lua": ["bravo", "bravo", "alpha"]})
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("alpha → bravo", out)
        self.assertNotIn("alpha → alpha", out)

    def test_mod_set_difference_is_reported(self):
        first = write_log(self.path("game_600.log"), uid_text="uid-alpha uid-bravo")
        second = write_log(self.path("game_600b.log"), uid_text="uid-alpha")
        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("набор модов в игре РАЗНЫЙ", out)
        self.assertIn("uid-bravo", out)

    def test_json_output_and_manifest_content(self):
        first = write_log(self.path("game_700.log"), beat=3, hash0=("aa", "bb"))
        second = write_log(self.path("game_700b.log"), beat=3, hash0=("aa", "cc"))

        mods = Path(self.dir.name) / "mods"
        (mods / "alpha").mkdir(parents=True)
        (mods / "alpha" / "mod_info.lua").write_text('name = "Alpha"\nuid = "uid-alpha"\nversion = 1\n', encoding="utf-8")
        (mods / "alpha" / "hook").mkdir()
        (mods / "alpha" / "hook" / "a.lua").write_text("-- same\n", encoding="utf-8")
        mine = Path(self.path("mine.json"))
        desync_verdict.desync_manifest.main(["make", "--mods", str(mods), "--out", str(mine)])

        (mods / "alpha" / "hook" / "a.lua").write_text("-- different\n", encoding="utf-8")
        theirs = Path(self.path("theirs.json"))
        desync_verdict.desync_manifest.main(["make", "--mods", str(mods), "--out", str(theirs)])

        code, out, _ = self.run_verdict(first, second, "--manifest", str(mine), str(theirs), "--json")
        self.assertEqual(code, 0)
        payload = json.loads(out)
        self.assertTrue(payload["verdict"]["content"]["checked"])
        self.assertEqual([item["uid"] for item in payload["verdict"]["content"]["different_content"]], ["uid-alpha"])
        self.assertTrue(payload["verdict"]["desync"]["diverged_at_start"])
        self.assertEqual(payload["verdict"]["game"], "700")
        self.assertIn("uid-alpha", [mod for culprit in payload["culprits"] for mod in culprit["mods"]])

    def test_single_client_is_not_compared(self):
        alone = write_log(self.path("game_900.log"), beat=1, hash0=("aaaa", "bbbb"))
        code, out, _ = self.run_verdict(alone)
        self.assertEqual(code, 0)
        self.assertIn("один клиент", out)
        self.assertNotIn("порядок загрузки сим-модов РАЗНЫЙ", out)
        self.assertIn("ВИНОВНИК НЕ НАЗВАН", out)

    def test_fingerprint_pillar_names_unit_and_field(self):
        def finger(uid_order, hp):
            lines = []
            for index, (uid, version, location) in enumerate(uid_order, 1):
                lines.append("[SCD_MODFINGER] order {} {} v{} {}".format(index, uid, version, location))
            lines.append("[SCD_MODFINGER] order-total n={} h=1".format(len(uid_order)))
            lines.append(
                "info: Hooked /units/uaa0310/uaa0310_unit.bp with "
                "/mods/roguelikemode/hook/units/uaa0310/uaa0310_unit.bp"
            )
            lines.append(
                "info: Hooked /units/uaa0310/uaa0310_unit.bp with "
                "/mods/blackopsfaf-unleashed/hook/units/uaa0310/uaa0310_unit.bp"
            )
            lines.append(
                "[SCD_MODFINGER] unit a=1 id=42 bp=uaa0310 hp={} m=500 e=5000 bt=60 sh=0".format(hp)
            )
            lines.append("warning: Desync at beat 1 tick 0.2")
            return lines

        roguelike = ("roguelike-mode-v31", "31", "/mods/roguelikemode")
        unleashed = ("9e8ea941-u00000026000", "26", "/mods/blackopsfaf-unleashed")
        first = self.path("game_950.log")
        second = self.path("game_950b.log")
        Path(first).write_text("\r\n".join(finger([roguelike, unleashed], 10000)) + "\r\n", encoding="utf-8")
        Path(second).write_text("\r\n".join(finger([unleashed, roguelike], 9500)) + "\r\n", encoding="utf-8")

        code, out, _ = self.run_verdict(first, second)
        self.assertEqual(code, 0)
        self.assertIn("состояние юнитов РАЗОШЛОСЬ", out)
        self.assertIn("hp 10000≠9500", out)
        # виновник доказан отпечатком, а не только строками Hooked
        self.assertIn("отпечаток [SCD_MODFINGER] + строки Hooked", out)

    def test_missing_file_and_mixed_games_are_rejected(self):
        first = write_log(self.path("game_800.log"))
        other = write_log(self.path("game_801.log"))
        code, _, err = self.run_verdict(first, self.path("nope.log"))
        self.assertEqual(code, 2)
        self.assertIn("нет файла", err)
        code, _, err = self.run_verdict(first, other)
        self.assertEqual(code, 2)
        self.assertIn("разных игр", err)


if __name__ == "__main__":
    unittest.main()
