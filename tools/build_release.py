#!/usr/bin/env python3
"""Собирает релизные архивы обоих модов и пересчитывает SHA256SUMS.txt.

В репозитории два независимых FAF-мода:

* корень репозитория — игровой мод **Supreme Commander Domain**;
* `desync-probe/` — пассивный диагностический мод **Desync Probe** (без опций).

Архивы и суммы лежат в `releases/`. Это артефакт для тестов и SHA-контроля (в Vault мод загружается папкой),
поэтому сборка детерминированная: фиксированная дата записей и отсортированный
порядок файлов дают один и тот же SHA-256 при одном и том же содержимом.

    python3 tools/build_release.py               # собрать оба архива, обновить SHA256SUMS.txt
    python3 tools/build_release.py --check       # ничего не писать, проверить SHA256SUMS.txt
    python3 tools/build_release.py --keep 3      # сколько последних архивов каждого мода хранить
"""

import argparse
import hashlib
import re
import shutil
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RELEASES = ROOT / "releases"
SUMS = RELEASES / "SHA256SUMS.txt"

# В архив мода попадают ТОЛЬКО файлы мода: mod_info.lua + hook/ + lua/ + textures/
# (значки глаза кнопки вида, v69).
# Документация (README, AGENTS, CHANGELOG, docs/)
# остаётся в репозитории и в папку мода не ставится: это не часть мода.

MAIN_PATTERN = "Supreme-Commander-Domain-E4-v{version}.zip"
PROBE_PATTERN = "Desync-Probe-v{version}.zip"

# Фиксированная дата внутри архива: воспроизводимый SHA-256.
FIXED_DATE = (2026, 1, 1, 0, 0, 0)


def read_version(mod_dir, key="version"):
    text = (mod_dir / "mod_info.lua").read_text(encoding="utf-8")
    match = re.search(r'(?m)^\s*{}\s*=\s*"?([^"\n]+?)"?\s*$'.format(key), text)
    if not match:
        raise SystemExit("не найдено поле {} в {}".format(key, mod_dir / "mod_info.lua"))
    return match.group(1)


def collect(mod_dir, folders, extra_files=()):
    """Файлы мода в стабильном порядке: (абсолютный путь, имя внутри архива)."""
    entries = []
    for name in extra_files:
        path = mod_dir / name
        if not path.is_file():
            raise SystemExit("нет файла {}".format(path))
        entries.append((path, name))
    for folder in folders:
        base = mod_dir / folder
        if not base.is_dir():
            raise SystemExit("нет папки {}".format(base))
        for path in sorted(base.rglob("*")):
            if path.is_file():
                entries.append((path, path.relative_to(mod_dir).as_posix()))
    return sorted(entries, key=lambda item: item[1])


def build(mod_dir, archive_name, archive_root, folders, extra_files):
    entries = collect(mod_dir, folders, extra_files)
    archive = RELEASES / archive_name
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as handle:
        for path, name in entries:
            info = zipfile.ZipInfo("{}/{}".format(archive_root, name), date_time=FIXED_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            handle.writestr(info, path.read_bytes())
    return archive, len(entries)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 256), b""):
            digest.update(chunk)
    return digest.hexdigest()


def known(pattern, keep):
    """Последние `keep` архивов одного мода, старые — на удаление."""
    found = []
    for path in RELEASES.glob(pattern.format(version="*")):
        match = re.search(r"v(\d+)\.zip$", path.name)
        if match:
            found.append((int(match.group(1)), path))
    found.sort()
    return found[-keep:], found[:-keep]


def main(argv):
    parser = argparse.ArgumentParser(description="Сборка архивов двух модов и SHA256SUMS.txt")
    parser.add_argument("--keep", type=int, default=3, help="сколько последних архивов каждого мода держать")
    parser.add_argument("--check", action="store_true", help="только проверить SHA256SUMS.txt")
    args = parser.parse_args(argv)

    probe_dir = ROOT / "desync-probe"
    main_version = int(read_version(ROOT))
    probe_version = int(read_version(probe_dir))

    if args.check:
        expected = {}
        for pattern, version in ((MAIN_PATTERN, main_version), (PROBE_PATTERN, probe_version)):
            archive = RELEASES / pattern.format(version=version)
            if not archive.is_file():
                print("нет архива: {}".format(archive.name), file=sys.stderr)
                return 1
            expected[archive.name] = sha256(archive)
        problems = 0
        listed = {}
        for line in SUMS.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            digest, name = line.split()
            listed[name] = digest
        for name, digest in expected.items():
            if listed.get(name) != digest:
                print("SHA не совпадает: {} (в файле {}, посчитано {})".format(name, listed.get(name), digest), file=sys.stderr)
                problems += 1
        print("проверено: {} архивов, расхождений: {}".format(len(expected), problems))
        return 1 if problems else 0

    # Папка внутри архива — имя, под которым мод ставится в mods/ (его ждёт Vault).
    main_archive, main_count = build(
        ROOT,
        MAIN_PATTERN.format(version=main_version),
        "faf-base-domains",
        ("hook", "lua", "textures"),
        ("mod_info.lua",),
    )
    probe_archive, probe_count = build(
        probe_dir,
        PROBE_PATTERN.format(version=probe_version),
        "desync-probe",
        ("hook", "lua"),
        ("mod_info.lua",),
    )

    removed = []
    for pattern, version in ((MAIN_PATTERN, main_version), (PROBE_PATTERN, probe_version)):
        keep, drop = known(pattern, args.keep)
        if version not in [item[0] for item in keep]:
            raise SystemExit("собранный архив v{} не попал в хранимые — увеличьте --keep".format(version))
        for old_version, path in drop:
            path.unlink()
            removed.append(path.name)

    archives = sorted(path for path in RELEASES.glob("*.zip"))
    lines = ["{}  {}".format(sha256(path), path.name) for path in archives]
    SUMS.write_text("\n".join(lines) + "\n", encoding="utf-8")

    print("Supreme Commander Domain v{}: {} файлов → {} ({} B)".format(main_version, main_count, main_archive.name, main_archive.stat().st_size))
    print("Desync Probe v{}:              {} файлов → {} ({} B)".format(probe_version, probe_count, probe_archive.name, probe_archive.stat().st_size))
    if removed:
        print("удалены старые архивы: {}".format(", ".join(removed)))
    print("SHA256SUMS.txt: {} записей".format(len(lines)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
