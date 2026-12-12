"""Тесты определителя виновника десинка (tools/modfinger.py).

Проверяем главное обещание инструмента: по двум логам одной игры он называет
конкретную причину — на какой позиции разошёлся порядок модов, у какого юнита
разошлось состояние и какие моды патчат его blueprint.
"""

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("modfinger", ROOT / "tools" / "modfinger.py")
modfinger = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(modfinger)

ROGUELIKE = ("roguelike-mode-v31", "31", "/mods/roguelikemode")
UNLEASHED = ("9e8ea941-c306-aaaf-b367-u00000026000", "26", "/mods/blackopsfaf-unleashed")
DOMAIN = ("supreme_commander_domain_29", "29", "/mods/faf-base-domains")


def order_lines(mods):
    return [
        "[DESYNC_PROBE] order {} {} v{} {}".format(index, uid, version, location)
        for index, (uid, version, location) in enumerate(mods, 1)
    ]


def unit_line(army, entity_id, bp, hp=10000, mass=500, energy=5000, build_time=60, shield=0):
    return (
        "[DESYNC_PROBE] unit a={} id={} bp={} hp={} m={} e={} bt={} sh={}".format(
            army, entity_id, bp, hp, mass, energy, build_time, shield
        )
    )


def make_log(directory, name, mods, units, hooks=(), desync_beat=None):
    game = "".join(character for character in name.split("-")[0] if character.isdigit())
    lines = ["info: Client version: 2026.11.2", "info: REPLAY ID: {}".format(game or "1")]

    for index, (uid, version, location) in enumerate(mods, 1):
        lines.append("[DESYNC_PROBE] order {} {} v{} {}".format(index, uid, version, location))
    lines.append("[DESYNC_PROBE] order-total n={} h=1".format(len(mods)))

    for target, mod_path in hooks:
        lines.append("info: Hooked {} with {}".format(target, mod_path))

    lines.extend(units)

    if desync_beat is not None:
        lines.append("warning: Desync at beat {} tick 0.2".format(desync_beat))

    path = Path(directory) / name
    path.write_text("\r\n".join(lines) + "\r\n", encoding="utf-8")
    return str(path)


class TagCompatibilityTests(unittest.TestCase):
    """Проба пишет свой тег, старые логи читаются тем же кодом."""

    LINE = "[{}] unit a=1 id=42 bp=uaa0310 hp=10000 m=500 e=5000 bt=60 sh=0"

    def read(self, tag):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "game_777.log"
            path.write_text(self.LINE.format(tag) + "\n", encoding="utf-8")
            return modfinger.read_log(str(path))

    def test_reads_the_probe_tag(self):
        log = self.read("DESYNC_PROBE")
        self.assertTrue(log["has_fingerprint"])
        self.assertEqual(log["units"][(1, 42)]["hp"], 10000)

    def test_reads_the_legacy_tag_of_older_logs(self):
        log = self.read("SCD_MODFINGER")
        self.assertTrue(log["has_fingerprint"])
        self.assertEqual(log["units"][(1, 42)]["hp"], 10000)

    def test_prefix_is_the_probe_tag(self):
        self.assertEqual(modfinger.FINGER_PREFIX, "[DESYNC_PROBE] ")


class ModFingerTests(unittest.TestCase):
    BP_HOOKS = [
        ("/units/uaa0310/uaa0310_unit.bp", "/mods/roguelikemode/hook/units/uaa0310/uaa0310_unit.bp"),
        ("/units/uaa0310/uaa0310_unit.bp", "/mods/blackopsfaf-unleashed/hook/units/uaa0310/uaa0310_unit.bp"),
    ]

    def verdict(self, first, second):
        logs = [modfinger.read_log(first), modfinger.read_log(second)]
        return modfinger.compare(logs)

    def test_names_the_culprits_when_a_shared_blueprint_diverges(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(
                directory,
                "game_28258041.log",
                [ROGUELIKE, UNLEASHED, DOMAIN],
                [unit_line(1, 42, "uaa0310", hp=10000)],
                self.BP_HOOKS,
                desync_beat=1,
            )
            second = make_log(
                directory,
                "game_28258041-2.log",
                [UNLEASHED, ROGUELIKE, DOMAIN],
                [unit_line(1, 42, "uaa0310", hp=9500)],
                self.BP_HOOKS,
                desync_beat=1,
            )
            verdict = self.verdict(first, second)

        self.assertTrue(verdict["fingerprint"])
        self.assertEqual(verdict["desync_beats"], [1])
        self.assertIn("game_28258041-2.log", verdict["order"])
        shifts = {shift["uid"]: (shift["from"], shift["to"]) for shift in verdict["order"]["game_28258041-2.log"]["shifts"]}
        self.assertEqual(shifts[ROGUELIKE[0]], (1, 2))
        self.assertEqual(len(verdict["unit_differences"]), 1)
        difference = verdict["unit_differences"][0]
        self.assertEqual(difference["bp"], "uaa0310")
        self.assertEqual(difference["fields"]["hp"], (10000, 9500))
        self.assertEqual(
            sorted(verdict["culprits_with_relative_shift"]), sorted([ROGUELIKE[0], UNLEASHED[0]])
        )

    def test_order_difference_without_state_difference_has_no_culprits(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_1.log", [ROGUELIKE, UNLEASHED], [unit_line(1, 42, "uaa0310")])
            second = make_log(directory, "game_1-2.log", [UNLEASHED, ROGUELIKE], [unit_line(1, 42, "uaa0310")])
            verdict = self.verdict(first, second)

        self.assertIn("game_1-2.log", verdict["order"])
        self.assertEqual(verdict["unit_differences"], [])
        self.assertEqual(verdict["culprits_with_relative_shift"], [])

    def test_identical_clients_report_no_divergence(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_2.log", [ROGUELIKE, UNLEASHED], [unit_line(1, 7, "uel0001")])
            second = make_log(directory, "game_2-2.log", [ROGUELIKE, UNLEASHED], [unit_line(1, 7, "uel0001")])
            verdict = self.verdict(first, second)

        self.assertEqual(verdict["order"], {})
        self.assertEqual(verdict["unit_differences"], [])
        lines = "\n".join(modfinger.describe(verdict))
        self.assertIn("порядок сим-модов одинаков", lines)
        self.assertIn("состояние юнитов на старте одинаковое", lines)

    def test_missing_units_are_reported_as_a_set_difference(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_3.log", [ROGUELIKE], [unit_line(1, 7, "uel0001"), unit_line(1, 8, "uel0201")])
            second = make_log(directory, "game_3-2.log", [ROGUELIKE], [unit_line(1, 7, "uel0001")])
            verdict = self.verdict(first, second)

        self.assertEqual(len(verdict["unit_differences"]), 1)
        self.assertEqual(verdict["unit_differences"][0]["only_in_reference"], [(1, 8)])
        self.assertEqual(verdict["unit_differences"][0]["only_in_client"], [])

    def test_legacy_logs_still_get_an_order_comparison(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_4.log", [], [])
            second = make_log(directory, "game_4-2.log", [], [])
            for path, mods in ((first, [ROGUELIKE, UNLEASHED]), (second, [UNLEASHED, ROGUELIKE])):
                body = Path(path).read_text(encoding="utf-8").replace("\r\n", "\n")
                block = "info: Active game mods for blueprint loading:\n"
                for uid, version, location in mods:
                    block += 'info:         "{}" v{} ({}) by test\n'.format(uid, version, uid)
                Path(path).write_text((block + body).replace("\n", "\r\n"), encoding="utf-8")

            verdict = self.verdict(first, second)

        self.assertFalse(verdict["fingerprint"])
        self.assertIn("game_4-2.log", verdict["order"])
        self.assertTrue(verdict["order"]["game_4-2.log"].get("source") == "legacy")
        text = "\n".join(modfinger.describe(verdict))
        self.assertIn("отпечатка нет", text)

    def test_json_verdict_is_machine_readable(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_5.log", [ROGUELIKE], [unit_line(1, 9, "uel0001", hp=100)])
            second = make_log(directory, "game_5-2.log", [ROGUELIKE], [unit_line(1, 9, "uel0001", hp=50)])
            with contextlib.redirect_stdout(io.StringIO()):
                code = modfinger.main([first, second, "--json"])
            verdict = self.verdict(first, second)

        self.assertEqual(code, 0)
        payload = json.dumps({"verdict": verdict})
        self.assertIn("unit_differences", payload)

    def test_logs_from_different_games_are_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_6.log", [ROGUELIKE], [])
            second = make_log(directory, "game_7.log", [ROGUELIKE], [])
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                code = modfinger.main([first, second])

        self.assertEqual(code, 2)

    def test_recipe_tells_how_to_force_the_divergence(self):
        with tempfile.TemporaryDirectory() as directory:
            first = make_log(directory, "game_8.log", [ROGUELIKE, UNLEASHED], [unit_line(1, 42, "uaa0310", hp=10000)], self.BP_HOOKS)
            second = make_log(directory, "game_8-2.log", [UNLEASHED, ROGUELIKE], [unit_line(1, 42, "uaa0310", hp=9500)], self.BP_HOOKS)
            verdict = self.verdict(first, second)

        steps = modfinger.recipe(verdict)
        text = "\n".join(steps)
        self.assertIn("Desync at beat 1", text)
        self.assertIn("DESYNC_PROBE", text)
        self.assertIn(ROGUELIKE[0], text)


class SingleLogInspectTests(unittest.TestCase):
    def test_inspect_shows_the_recorded_order_and_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            path = make_log(
                directory,
                "game_9.log",
                [ROGUELIKE, UNLEASHED],
                [unit_line(1, 5, "uel0001"), unit_line(2, 6, "ual0001")],
            )
            log = modfinger.read_log(path)
        text = "\n".join(modfinger.inspect(log))
        self.assertIn("отпечаток есть: 2 модов", text)
        self.assertIn("roguelike-mode-v31", text)
        self.assertIn("юнитов в дампе: 2", text)
        self.assertIn("армия 2: 1 юнит(ов)", text)

    def test_inspect_says_when_the_fingerprint_is_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            path = make_log(directory, "game_10.log", [], [])
            log = modfinger.read_log(path)
        text = "\n".join(modfinger.inspect(log))
        self.assertIn("отпечатка нет", text)


if __name__ == "__main__":
    unittest.main()
