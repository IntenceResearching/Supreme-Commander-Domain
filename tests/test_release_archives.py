"""Release archives must be installable as-is for both mods.

An archive without `mod_info.lua` inside its top folder is not a mod: FAF reads
that file to mount anything. This guard exists because it is exactly the mistake
that is easy to make when packaging by hand or when adding a second mod: the
build copied hook/ and lua/ and silently skipped mod_info.lua.

Also checked: every archive in the repository is listed in `SHA256SUMS.txt` with
the right digest (so a stale hash cannot ship), and only a bounded number of
archives is kept (rule from earlier releases: the last ten per mod).
"""

import hashlib
import re
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RELEASES = ROOT / "releases"

#: (префикс имени архива, папка внутри архива, исходники мода, сколько хранить)
ARCHIVES = (
    ("Supreme-Commander-Domain-E4-v", "faf-base-domains", ROOT, 3),
    ("Desync-Probe-v", "desync-probe", ROOT / "desync-probe", 3),
)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 256), b""):
            digest.update(chunk)
    return digest.hexdigest()


def archives():
    for prefix, folder, source, keep in ARCHIVES:
        found = []
        for path in RELEASES.glob(prefix + "*.zip"):
            match = re.search(r"v(\d+)\.zip$", path.name)
            if match:
                found.append((int(match.group(1)), path))
        found.sort()
        yield prefix, folder, source, keep, found


class ReleaseArchiveTests(unittest.TestCase):
    def test_every_archive_ships_mod_info_inside_its_folder(self):
        for _prefix, folder, _source, _keep, found in archives():
            self.assertTrue(found, "no archives found for {}".format(folder))
            for _version, path in found:
                with zipfile.ZipFile(path) as handle:
                    names = handle.namelist()
                    self.assertIn("{}/mod_info.lua".format(folder), names, path.name)
                    entry = handle.read("{}/mod_info.lua".format(folder)).decode("utf-8")
                # мод обязан найти себя по uid, а имя в mod_info — быть осмысленным
                self.assertRegex(entry, r'(?m)^\s*uid\s*=\s*"\S+"')
                self.assertRegex(entry, r'(?m)^\s*version\s*=\s*\d+')

    def test_current_archives_match_their_mod_info(self):
        for _prefix, folder, source_dir, _keep, found in archives():
            version, path = found[-1]
            source = (source_dir / "mod_info.lua").read_text(encoding="utf-8")
            source_version = int(re.search(r"(?m)^\s*version\s*=\s*(\d+)", source).group(1))
            self.assertEqual(version, source_version, "{} is stale".format(path.name))
            with zipfile.ZipFile(path) as handle:
                packed = handle.read("{}/mod_info.lua".format(folder)).decode("utf-8")
            self.assertEqual(packed, source, "{} has an outdated mod_info.lua".format(path.name))

    def test_sha256sums_lists_every_archive_and_matches(self):
        listed = {}
        for line in (RELEASES / "SHA256SUMS.txt").read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            digest, name = line.split()
            listed[name] = digest

        present = sorted(path.name for path in RELEASES.glob("*.zip"))
        self.assertEqual(sorted(listed), present, "SHA256SUMS.txt must list exactly the archives present")
        for name, digest in listed.items():
            self.assertEqual(sha256(RELEASES / name), digest, name)

    def test_keeps_only_the_configured_number_of_archives(self):
        for prefix, _folder, _source, keep, found in archives():
            self.assertLessEqual(len(found), keep, "{} archives: {}".format(prefix, [path.name for _, path in found]))

    def test_current_archive_ships_only_mod_files(self):
        """В архиве текущей сборки только то, что грузит движок: mod_info.lua, hook/, lua/.

        Документация (README, AGENTS, CHANGELOG, docs/)
        живёт в репозитории: в папке мода ей делать нечего. Правило
        введено в v40; архивы v30…v39 ещё возили доки и лежат в дереве только
        как история сборок, поэтому проверяется самая свежая сборка каждого мода.
        """
        for _prefix, folder, _source, _keep, found in archives():
            self.assertTrue(found)
            _version, path = found[-1]
            with zipfile.ZipFile(path) as handle:
                names = handle.namelist()
            for name in names:
                self.assertTrue(name.startswith(folder + "/"), name)
                inner = name[len(folder) + 1:]
                self.assertTrue(
                    inner == "mod_info.lua" or inner.startswith("hook/") or inner.startswith("lua/")
                    or inner.startswith("textures/"),
                    "{}: {} не файл мода".format(path.name, name),
                )
                self.assertFalse(inner.lower().endswith((".md", ".txt", ".pdf")), name)


    def test_probe_archive_has_no_options_and_no_ui(self):
        _prefix, _folder, _source, _keep, found = next(item for item in archives() if item[1] == "desync-probe")
        with zipfile.ZipFile(found[-1][1]) as handle:
            names = handle.namelist()
        self.assertFalse([name for name in names if "option" in name.lower()], names)
        self.assertFalse([name for name in names if "/lua/ui/" in name], names)


if __name__ == "__main__":
    unittest.main()
