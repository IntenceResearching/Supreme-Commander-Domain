"""Тесты сканера клиентских логов FAF (tools/desync_scan.py).

Сканер нужен, чтобы по любому новому набору логов сразу видеть: был ли десинк,
на каком beat он впервые проявился, совпадали ли контрольные суммы на beat 0 и
совпадал ли порядок загрузки сим-модов у клиентов одной игры.
"""

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("desync_scan", ROOT / "tools" / "desync_scan.py")
desync_scan = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(desync_scan)

MOD_BLOCK = """info: Active game mods for blueprint loading:
info:         "Roguelike Mode"                v31 (roguelike-mode-v31)                   by Nuggets
info:         "BrewLAN"                       v0.9 (25D57D85-7D84-27HT-A501-BR3WL4N0000899) by Balthazar
info:         "Supreme Commander Domain"      v28 (supreme_commander_domain_28)          by MacJoystick
"""


def write_log(directory, name, body):
    path = Path(directory) / name
    path.write_text(body.replace("\n", "\r\n"), encoding="utf-8")
    return str(path)


class DesyncScanTests(unittest.TestCase):
    def scan(self, body, name="game_28258041.log"):
        with tempfile.TemporaryDirectory() as directory:
            path = write_log(directory, name, body)
            return desync_scan.scan(path)

    def test_collects_every_desync_event_not_only_the_first(self):
        result = self.scan(
            "info: Client version: 2026.11.2\n"
            "warning: Desync at beat 1 tick 0.2\n"
            "warning: Desync at beat 6204 tick 620.5\n"
            "warning: Desync at beat 6813 tick 681.4\n"
        )
        self.assertEqual([event["beat"] for event in result["desync_events"]], [1, 6204, 6813])

    def test_reads_checksums_with_peer_names(self):
        result = self.scan(
            "warning: Checksum for beat 0 mismatched: aaa (sim) != bbb (Salo2016).\n"
            "warning: Checksum for beat 7300 mismatched: ccc (sim) != ddd (Th3_06s3rv4t0r).\n"
        )
        self.assertEqual(len(result["checksums"]), 2)
        self.assertEqual(result["peers"], ["Salo2016", "Th3_06s3rv4t0r"])
        self.assertEqual(result["first_divergent_beat"], 0)

    def test_scans_all_mod_orders_not_just_the_first_block(self):
        result = self.scan(MOD_BLOCK)
        self.assertEqual(
            [mod["uid"] for mod in result["sim_mod_order"]],
            ["roguelike-mode-v31", "25D57D85-7D84-27HT-A501-BR3WL4N0000899", "supreme_commander_domain_28"],
        )

    def test_counts_humans_and_transmitted_mod_set(self):
        result = self.scan(
            "debug: GpgNetSend\tPlayerOption\t238023\tFaction\t1\n"
            "debug: GpgNetSend\tPlayerOption\t376071\tFaction\t2\n"
            "debug: GpgNetSend\tPlayerOption\t238023\tColor\t3\n"
            "debug: GpgNetSend\tGameMods\tuids\tuid-a uid-b\n"
        )
        self.assertEqual(result["humans"], ["238023", "376071"])
        self.assertEqual(result["sent_mod_uids"], ["uid-a", "uid-b"])

    def test_game_id_comes_from_the_filename_and_replay_marker(self):
        self.assertEqual(self.scan("info: REPLAY ID: 28258041\n")["game"], "28258041")

    def test_report_flags_a_different_mod_order(self):
        first = self.scan(MOD_BLOCK)
        second = self.scan(
            "info: Active game mods for blueprint loading:\n"
            'info:         "Supreme Commander Domain"      v28 (supreme_commander_domain_28)          by MacJoystick\n'
            'info:         "BrewLAN"                       v0.9 (25D57D85-7D84-27HT-A501-BR3WL4N0000899) by Balthazar\n'
            'info:         "Roguelike Mode"                v31 (roguelike-mode-v31)                   by Nuggets\n',
            name="game_28258041-2.log",
        )
        lines = desync_scan.describe_game("28258041", [first, second])
        text = "\n".join(lines)
        self.assertIn("порядок сим-модов РАЗНЫЙ", text)
        self.assertIn("supreme_commander_domain_28", text)

    def test_report_says_when_there_was_nothing_to_compare(self):
        solo = self.scan("info: Client version: 2026.11.2\n")
        text = "\n".join(desync_scan.describe_game("28256372", [solo]))
        self.assertIn("десинка нет", text)

    def test_report_marks_start_state_divergence(self):
        first = self.scan("warning: Checksum for beat 0 mismatched: aaa (sim) != bbb (X).\n"
                          "warning: Desync at beat 1 tick 0.2\n")
        second = self.scan("warning: Checksum for beat 0 mismatched: ccc (sim) != aaa (Y).\n"
                           "warning: Desync at beat 1 tick 0.2\n", name="game_28258041-2.log")
        text = "\n".join(desync_scan.describe_game("28258041", [first, second]))
        self.assertIn("расхождение стартового состояния", text)


if __name__ == "__main__":
    unittest.main()
