#!/usr/bin/env python3
"""Манифест установленных модов: доказательство «одни и те же файлы или нет».

Третий, независимый от игры столп определения десинка (DESYNC.md §3). Логи
показывают порядок применения файлов, отпечаток мода — состояние юнитов, а этот
инструмент отвечает на вопрос «а файлы-то у вас одинаковые?». Он не требует ни
игры, ни нашего мода: считается по папке `mods` на машине игрока.

    python3 tools/desync_manifest.py make --mods "...\\mods" --out manifest.json
    python3 tools/desync_manifest.py compare mine.json his.json

`make` обходит папки модов, читает `mod_info.lua` (name/uid/version) и считает
SHA-256 каждого файла, влияющего на симмуляцию: `hook/`, `units/`, `lua/`,
`*.bp`, `mod_info.lua`. Тяжёлые медиафайлы (звук, текстуры, видео, архивы) в
хеш не попадают — только размер: они не меняют состояние симмуляции, а манифест
должен остаться маленьким и быстрым.

`compare` печатает три класса расхождений:

  * набор — мод есть только у одного игрока (uid или версия разошлись);
  * содержимое — один uid, разные файлы (вот это и есть «одинаковый мод,
    разные версии на диске»);
  * совпадение — файлы идентичны, значит причина не в содержимом.

Выход `--json` — машинно-читаемый вердикт, его можно приложить к баг-репорту.
"""

import argparse
import hashlib
import json
import os
import re
import sys

MANIFEST_VERSION = 1

NAME_RE = re.compile(r'^\s*name\s*=\s*"([^"]*)"', re.M)
UID_RE = re.compile(r'^\s*uid\s*=\s*"([^"]*)"', re.M)
VERSION_RE = re.compile(r"^\s*version\s*=\s*(\d+)", re.M)

# Файлы, которые не влияют на симмуляцию: их хешировать незачем.
MEDIA_EXTENSIONS = {
    ".dds", ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".wav", ".mp3", ".ogg", ".wma",
    ".bik", ".sfd", ".scd", ".movie", ".avi", ".mp4", ".ttf", ".otf",
}
# Эти пути меняют состояние игры: их хешируем всегда.
SIM_PATH_PREFIXES = ("hook/", "units/", "lua/", "projectiles/", "props/", "buffs/")


def sha256_file(path, chunk=1024 * 256):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(chunk)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def read_mod_info(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return None

    name = NAME_RE.search(text)
    uid = UID_RE.search(text)
    version = VERSION_RE.search(text)
    return {
        "name": name.group(1) if name else None,
        "uid": uid.group(1) if uid else None,
        "version": int(version.group(1)) if version else None,
    }


def is_sim_relevant(relative_path):
    lowered = relative_path.replace("\\", "/").lower()
    if lowered.endswith(".bp"):
        return True
    if lowered == "mod_info.lua" or lowered.endswith("/mod_info.lua"):
        return True
    return lowered.startswith(SIM_PATH_PREFIXES)


def build_manifest(mods_dir):
    """Обходит `mods_dir` и возвращает манифест всех найденных модов."""
    mods = {}
    problems = []

    if not os.path.isdir(mods_dir):
        raise SystemExit("нет папки: {}".format(mods_dir))

    for entry in sorted(os.listdir(mods_dir)):
        folder = os.path.join(mods_dir, entry)
        if not os.path.isdir(folder):
            continue

        info_path = os.path.join(folder, "mod_info.lua")
        if not os.path.isfile(info_path):
            continue

        info = read_mod_info(info_path) or {}
        uid = info.get("uid") or entry
        files = {}
        media = {}

        for root, _dirnames, filenames in os.walk(folder):
            for filename in sorted(filenames):
                full = os.path.join(root, filename)
                relative = os.path.relpath(full, folder).replace("\\", "/")
                extension = os.path.splitext(filename)[1].lower()

                if extension in MEDIA_EXTENSIONS and not is_sim_relevant(relative):
                    try:
                        media[relative] = os.path.getsize(full)
                    except OSError:
                        problems.append("{}: не читается".format(relative))
                    continue

                try:
                    files[relative] = sha256_file(full)
                except OSError:
                    problems.append("{}: не читается".format(relative))

        tree = hashlib.sha256()
        for relative in sorted(files):
            tree.update(relative.encode("utf-8"))
            tree.update(files[relative].encode("utf-8"))

        if uid in mods:
            problems.append(
                "две папки с одним uid {}: {} и {}".format(uid, mods[uid]["folder"], entry)
            )

        mods[uid] = {
            "folder": entry,
            "name": info.get("name"),
            "version": info.get("version"),
            "tree": tree.hexdigest(),
            "files": files,
            "media": media,
        }

    return {
        "manifest_version": MANIFEST_VERSION,
        "mods_dir": os.path.abspath(mods_dir),
        "mods": mods,
        "problems": problems,
    }


def compare_manifests(mine, theirs):
    """Три класса расхождений между двумя машинами."""
    mine_mods, theirs_mods = mine.get("mods", {}), theirs.get("mods", {})
    verdict = {
        "only_mine": [],
        "only_theirs": [],
        "different_version": [],
        "different_content": [],
        "identical": [],
        "problems": (mine.get("problems") or []) + (theirs.get("problems") or []),
    }

    for uid, info in mine_mods.items():
        if uid not in theirs_mods:
            verdict["only_mine"].append({"uid": uid, "name": info.get("name"), "folder": info.get("folder")})
    for uid, info in theirs_mods.items():
        if uid not in mine_mods:
            verdict["only_theirs"].append({"uid": uid, "name": info.get("name"), "folder": info.get("folder")})

    for uid, info in mine_mods.items():
        other = theirs_mods.get(uid)
        if not other:
            continue

        if info.get("version") != other.get("version"):
            verdict["different_version"].append(
                {"uid": uid, "name": info.get("name"), "mine": info.get("version"), "theirs": other.get("version")}
            )

        if info.get("tree") == other.get("tree"):
            verdict["identical"].append({"uid": uid, "name": info.get("name")})
            continue

        mine_files, theirs_files = info.get("files", {}), other.get("files", {})
        changed = [path for path in mine_files if path in theirs_files and mine_files[path] != theirs_files[path]]
        only_mine_files = sorted(set(mine_files) - set(theirs_files))
        only_theirs_files = sorted(set(theirs_files) - set(mine_files))
        verdict["different_content"].append(
            {
                "uid": uid,
                "name": info.get("name"),
                "mine_folder": info.get("folder"),
                "theirs_folder": other.get("folder"),
                "changed": changed[:40],
                "only_mine": only_mine_files[:40],
                "only_theirs": only_theirs_files[:40],
            }
        )

    return verdict


def describe(verdict):
    lines = []
    if verdict["only_mine"] or verdict["only_theirs"]:
        lines.append("НАБОР РАЗНЫЙ:")
        for item in verdict["only_mine"]:
            lines.append("  только у меня: {} ({}) — {}".format(item["name"], item["uid"], item["folder"]))
        for item in verdict["only_theirs"]:
            lines.append("  только у него: {} ({}) — {}".format(item["name"], item["uid"], item["folder"]))
    if verdict["different_version"]:
        lines.append("ВЕРСИИ РАЗНЫЕ:")
        for item in verdict["different_version"]:
            lines.append("  {} ({}): {} против {}".format(item["name"], item["uid"], item["mine"], item["theirs"]))
    if verdict["different_content"]:
        lines.append("СОДЕРЖИМОЕ РАЗНОЕ (один uid, разные файлы):")
        for item in verdict["different_content"]:
            lines.append(
                "  {} ({}): {} против {}".format(item["name"], item["uid"], item["mine_folder"], item["theirs_folder"])
            )
            for path in item["changed"]:
                lines.append("    изменён: {}".format(path))
            for path in item["only_mine"]:
                lines.append("    есть только у меня: {}".format(path))
            for path in item["only_theirs"]:
                lines.append("    есть только у него: {}".format(path))
    if verdict["problems"]:
        lines.append("ПРОБЛЕМЫ ПРИ СБОРЕ:")
        for problem in verdict["problems"][:20]:
            lines.append("  {}".format(problem))

    if not (verdict["only_mine"] or verdict["only_theirs"] or verdict["different_version"] or verdict["different_content"]):
        lines.append("СОВПАДЕНИЕ: набор, версии и содержимое всех модов одинаковые")
        lines.append("  значит расхождение — не в файлах; смотрите порядок применения (desync_scan) и отпечаток (modfinger)")

    if verdict["identical"]:
        lines.append("идентичных модов: {}".format(len(verdict["identical"])))
    return lines


def main(argv):
    parser = argparse.ArgumentParser(description="Манифест установленных модов и сравнение двух машин")
    subparsers = parser.add_subparsers(dest="command", required=True)

    make_parser = subparsers.add_parser("make", help="собрать манифест из папки mods")
    make_parser.add_argument("--mods", required=True, help="путь к папке mods")
    make_parser.add_argument("--out", required=True, help="куда записать manifest.json")

    compare_parser = subparsers.add_parser("compare", help="сравнить два манифеста")
    compare_parser.add_argument("mine")
    compare_parser.add_argument("theirs")
    compare_parser.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)

    if args.command == "make":
        manifest = build_manifest(args.mods)
        with open(args.out, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle, indent=1, sort_keys=True, ensure_ascii=False)
        print(
            "манифест: {} модов, файлов: {} → {}".format(
                len(manifest["mods"]),
                sum(len(mod["files"]) for mod in manifest["mods"].values()),
                args.out,
            )
        )
        for problem in manifest["problems"]:
            print("  проблема: {}".format(problem), file=sys.stderr)
        return 0

    try:
        mine = json.load(open(args.mine, encoding="utf-8"))
        theirs = json.load(open(args.theirs, encoding="utf-8"))
    except (OSError, ValueError) as error:
        print("не читается манифест: {}".format(error), file=sys.stderr)
        return 2

    verdict = compare_manifests(mine, theirs)
    if args.json:
        print(json.dumps(verdict, indent=2, ensure_ascii=False))
        return 0

    for line in describe(verdict):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
