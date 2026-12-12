"""Тесты манифеста модов (tools/desync_manifest.py).

Манифест — независимый от игры способ доказать, что у игроков разные файлы
одного и того же мода: он считается по папке `mods`, а не по логу.
"""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("desync_manifest", ROOT / "tools" / "desync_manifest.py")
desync_manifest = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(desync_manifest)


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def make_mod(mods_dir, folder, uid, version, extra_files=None, name=None):
    """Папка и её имя не должны влиять на содержимое: так проверяется, что
    сравнение идёт по uid и файлам, а не по названию каталога."""
    base = Path(mods_dir) / folder
    write(
        base / "mod_info.lua",
        'name = "{}"\nuid = "{}"\nversion = {}\n'.format(name or uid, uid, version),
    )
    write(base / "hook/lua/sim/unit.lua", "do end\n")
    for relative, content in (extra_files or {}).items():
        write(base / relative, content)
    return base


class ManifestTests(unittest.TestCase):
    def test_manifest_records_uid_version_and_sim_files(self):
        with tempfile.TemporaryDirectory() as directory:
            make_mod(directory, "faf-base-domains", "supreme_commander_domain_29", 29, name="Supreme Commander Domain")
            write(Path(directory) / "faf-base-domains/units/x/x_unit.bp", "UnitBlueprint {}\n")
            write(Path(directory) / "faf-base-domains/textures/a.dds", "binary")

            manifest = desync_manifest.build_manifest(directory)
            mod = manifest["mods"]["supreme_commander_domain_29"]

        self.assertEqual(mod["version"], 29)
        self.assertEqual(mod["name"], "Supreme Commander Domain")
        self.assertIn("hook/lua/sim/unit.lua", mod["files"])
        self.assertIn("units/x/x_unit.bp", mod["files"])
        # медиа не хешируется, но размер запоминается
        self.assertIn("textures/a.dds", mod["media"])
        self.assertEqual(mod["media"]["textures/a.dds"], len("binary"))

    def test_two_identical_machines_report_no_difference(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            for directory in (first, second):
                make_mod(directory, "brewlan", "25D57D85", 0)
            verdict = desync_manifest.compare_manifests(
                desync_manifest.build_manifest(first), desync_manifest.build_manifest(second)
            )

        self.assertEqual(verdict["different_content"], [])
        self.assertEqual(verdict["only_mine"], [])
        text = "\n".join(desync_manifest.describe(verdict))
        self.assertIn("СОВПАДЕНИЕ", text)

    def test_same_uid_with_a_changed_file_is_proven(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            make_mod(first, "blackopsfaf-acus", "9e8ea941-acus", 20)
            make_mod(
                second,
                "blackopsfaf-acus",
                "9e8ea941-acus",
                20,
                extra_files={"hook/lua/abilitydefinition.lua": "do end\n"},
            )
            verdict = desync_manifest.compare_manifests(
                desync_manifest.build_manifest(first), desync_manifest.build_manifest(second)
            )

        self.assertEqual(len(verdict["different_content"]), 1)
        difference = verdict["different_content"][0]
        self.assertEqual(difference["uid"], "9e8ea941-acus")
        self.assertIn("hook/lua/abilitydefinition.lua", difference["only_theirs"])
        text = "\n".join(desync_manifest.describe(verdict))
        self.assertIn("СОДЕРЖИМОЕ РАЗНОЕ", text)
        self.assertIn("abilitydefinition.lua", text)

    def test_changed_bytes_in_the_same_path_are_reported_as_changed(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            make_mod(first, "mod-a", "uid-a", 1)
            make_mod(second, "mod-a", "uid-a", 1, extra_files={"hook/lua/sim/unit.lua": "do end\n-- other\n"})
            verdict = desync_manifest.compare_manifests(
                desync_manifest.build_manifest(first), desync_manifest.build_manifest(second)
            )

        self.assertEqual(len(verdict["different_content"]), 1)
        self.assertIn("hook/lua/sim/unit.lua", verdict["different_content"][0]["changed"])

    def test_missing_and_extra_mods_are_reported(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            make_mod(first, "mod-a", "uid-a", 1)
            make_mod(first, "mod-b", "uid-b", 1)
            make_mod(second, "mod-c", "uid-c", 1)
            # тот же мод, но папка называется иначе: имя папки расхождением не считается
            make_mod(second, "mod-b reuploaded", "uid-b", 1)
            verdict = desync_manifest.compare_manifests(
                desync_manifest.build_manifest(first), desync_manifest.build_manifest(second)
            )

        self.assertEqual([item["uid"] for item in verdict["only_mine"]], ["uid-a"])
        self.assertEqual([item["uid"] for item in verdict["only_theirs"]], ["uid-c"])
        # uid-b есть с двух сторон с одинаковым содержимым — расхождения нет,
        # хотя папки называются по-разному
        self.assertEqual(verdict["different_content"], [])
        self.assertIn("uid-b", [item["uid"] for item in verdict["identical"]])

    def test_version_mismatch_is_reported_separately(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            make_mod(first, "mod-a", "uid-a", 19)
            make_mod(second, "mod-a", "uid-a", 20)
            verdict = desync_manifest.compare_manifests(
                desync_manifest.build_manifest(first), desync_manifest.build_manifest(second)
            )

        self.assertEqual(verdict["different_version"][0]["mine"], 19)
        self.assertEqual(verdict["different_version"][0]["theirs"], 20)

    def test_duplicate_uid_folders_are_reported(self):
        with tempfile.TemporaryDirectory() as directory:
            make_mod(directory, "mod-a", "uid-a", 1)
            make_mod(directory, "mod-a-copy", "uid-a", 1)
            manifest = desync_manifest.build_manifest(directory)

        self.assertEqual(len(manifest["mods"]), 1)
        self.assertTrue(any("две папки с одним uid" in problem for problem in manifest["problems"]))

    def test_cli_writes_and_compares_manifests(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second, tempfile.TemporaryDirectory() as out:
            make_mod(first, "mod-a", "uid-a", 1)
            make_mod(second, "mod-a", "uid-a", 1, extra_files={"hook/lua/sim/unit.lua": "do end\n-- x\n"})
            mine = str(Path(out) / "mine.json")
            theirs = str(Path(out) / "theirs.json")

            self.assertEqual(desync_manifest.main(["make", "--mods", first, "--out", mine]), 0)
            self.assertEqual(desync_manifest.main(["make", "--mods", second, "--out", theirs]), 0)
            self.assertEqual(desync_manifest.main(["compare", mine, theirs, "--json"]), 0)

            verdict = json.loads(Path(mine).read_text(encoding="utf-8"))
            self.assertEqual(verdict["manifest_version"], desync_manifest.MANIFEST_VERSION)
            self.assertIn("uid-a", verdict["mods"])

    def test_missing_mods_folder_is_an_error(self):
        with self.assertRaises(SystemExit):
            desync_manifest.build_manifest("/nonexistent/mods/folder")


if __name__ == "__main__":
    unittest.main()
