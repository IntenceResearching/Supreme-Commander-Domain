#!/usr/bin/env python3
"""Определяет виновника десинка по отпечаткам клиентов (`[DESYNC_PROBE]`).

Отпечаток пишет отдельный пассивный мод Desync Probe (`desync-probe/`): порядок
загрузки сим-модов и состояние каждого юнита на старте. Логи старых версий
игрового мода (тег `[SCD_MODFINGER]`) читаются тем же кодом — старый тег
приводится к текущему при чтении. Два лога одной игры сравниваются
строка в строку, поэтому вместо рассуждений получается конкретика:

  * на какой позиции порядок модов разошёлся и какие моды там стоят;
  * у какого юнита разошлось состояние и в каком поле (hp / масса / энергия /
    время постройки / щит);
  * какие моды патчат blueprint этого юнита (из строк `Hooked /units/... .bp`);
  * кого из них можно назвать виновником: мод патчит разошедшийся blueprint и
    стоит в разном порядке у клиентов.

Использование:
    python3 tools/modfinger.py game_A.log                     # самопроверка одного лога
    python3 tools/modfinger.py game_A.log game_B.log [--json] # вердикт по двум-трём клиентам
"""

import argparse
import importlib.util
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def _load_scan():
    module_name = "desync_scan"
    if module_name in sys.modules:
        return sys.modules[module_name]
    spec = importlib.util.spec_from_file_location(module_name, os.path.join(HERE, "desync_scan.py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module


desync_scan = _load_scan()

#: Мод-проба Desync Probe пишет свой тег.
FINGER_PREFIX = "[DESYNC_PROBE] "
#: Более старые логи (игровой мод до v30) использовали этот тег — читаем и их,
#: приводя строку к текущему тегу до разбора, чтобы регэкспы остались одни.
LEGACY_PREFIXES = ("[SCD_MODFINGER] ",)
ORDER_RE = re.compile(r"\[DESYNC_PROBE\] order (\d+) (\S+) v(\S+) (\S+)")
ORDER_TOTAL_RE = re.compile(r"\[DESYNC_PROBE\] order-total n=(\d+) h=(\d+)")
UNIT_RE = re.compile(
    r"\[DESYNC_PROBE\] unit a=(-?\d+) id=(-?\d+) bp=(\S+) hp=(-?\d+) m=(-?\d+) e=(-?\d+) "
    r"bt=(-?\d+) sh=(-?\d+)"
)
SUM_RE = re.compile(r"\[DESYNC_PROBE\] sum a=(-?\d+) n=(\d+) h=(\d+)")
END_RE = re.compile(r"\[DESYNC_PROBE\] end mods=(\d+) units=(\d+) h=(\d+)")
STATE_RE = re.compile(r"\[DESYNC_PROBE\] state (\S+) tick=(-?\d+) units=(\d+) h=(\d+)")


def normalize_line(line):
    """Старый тег → текущий: один парсер на все поколения логов."""
    for legacy in LEGACY_PREFIXES:
        if legacy in line:
            return line.replace(legacy, FINGER_PREFIX)
    return line
HOOK_RE = re.compile(r"Hooked (\S+) with (\S+)")

UNIT_FIELDS = ("hp", "m", "e", "bt", "sh")


def read_log(path):
    order = []
    units = {}
    sums = {}
    states = {}
    end = None
    hooks = {}
    total = None

    for raw in desync_scan.read_lines(path):
        line = normalize_line(raw)
        match = ORDER_RE.search(line)
        if match:
            order.append(
                {"index": int(match.group(1)), "uid": match.group(2), "version": match.group(3), "location": match.group(4)}
            )
            continue

        match = ORDER_TOTAL_RE.search(line)
        if match:
            total = {"count": int(match.group(1)), "hash": match.group(2)}
            continue

        match = UNIT_RE.search(line)
        if match:
            key = (int(match.group(1)), int(match.group(2)))
            units[key] = {
                "army": key[0],
                "id": key[1],
                "bp": match.group(3).lower(),
                "hp": int(match.group(4)),
                "m": int(match.group(5)),
                "e": int(match.group(6)),
                "bt": int(match.group(7)),
                "sh": int(match.group(8)),
            }
            continue

        match = SUM_RE.search(line)
        if match:
            sums[int(match.group(1))] = {"n": int(match.group(2)), "h": match.group(3)}
            continue

        match = STATE_RE.search(line)
        if match:
            states[match.group(1)] = {"tick": int(match.group(2)), "units": int(match.group(3)), "h": match.group(4)}
            continue

        match = END_RE.search(line)
        if match:
            end = {"mods": int(match.group(1)), "units": int(match.group(2)), "h": match.group(3)}
            continue

        match = HOOK_RE.search(line)
        if match:
            target, source = match.group(1), match.group(2)
            mod = source
            if "/mods/" in source:
                mod = source.split("/mods/")[1].split("/hook/")[0]
            elif source.startswith("/schook"):
                mod = "FAF(schook)"
            hooks.setdefault(target, []).append(mod)

    scan = desync_scan.scan(path)
    return {
        "file": os.path.basename(path),
        "game": scan["game"],
        "order": order,
        "order_total": total,
        "units": units,
        "sums": sums,
        "states": states,
        "end": end,
        "hooks": hooks,
        "legacy_order": [mod["uid"] for mod in scan["sim_mod_order"]],
        "desyncs": scan["desync_events"],
        "checksums": scan["checksums"],
        "has_fingerprint": bool(order or units or end),
    }


def folder_to_uid(log):
    """Папка мода → uid: отпечаток даёт location, строки `Hooked` — папку."""
    mapping = {}
    for entry in log["order"]:
        folder = entry["location"].rstrip("/").rsplit("/", 1)[-1].lower()
        mapping[folder] = entry["uid"]
    return mapping


def relative_writer_order(log, writers):
    """Порядок, в котором эти моды применяются на этом клиенте."""
    mapping = folder_to_uid(log)
    positions = {}
    for entry in log["order"]:
        positions[entry["uid"]] = entry["index"]
    if not positions:
        for index, uid in enumerate(log["legacy_order"], 1):
            positions[uid] = index

    resolved = []
    for writer in writers:
        uid = mapping.get(writer.lower(), writer)
        if uid in positions:
            resolved.append((positions[uid], uid))
    resolved.sort()
    return [uid for _, uid in resolved]


def blueprint_writers(log, blueprint):
    """Моды, которые патчат blueprint юнита (`Hooked /units/<bp>/...bp`)."""
    wanted = blueprint.lower()
    writers = []
    for target, mods in log["hooks"].items():
        if not target.endswith(".bp"):
            continue
        name = target.rsplit("/", 1)[-1].lower()
        if name.split("_")[0] == wanted or "/{}/".format(wanted) in target.lower():
            for mod in mods:
                if mod not in writers:
                    writers.append(mod)
    return writers


def compare(logs):
    """Сравнивает клиентов одной игры и возвращает вердикт."""
    files = [log["file"] for log in logs]
    verdict = {
        "game": logs[0]["game"],
        "clients": files,
        "fingerprint": all(log["has_fingerprint"] for log in logs),
        "order": {},
        "unit_differences": [],
        "culprits": [],
        "culprits_with_relative_shift": [],
        "state_differences": {},
        "desync_beats": sorted({event["beat"] for log in logs for event in log["desyncs"]}),
    }

    # 1. Порядок сим-модов.
    ordered = [log for log in logs if log["order"]]
    if len(ordered) > 1:
        reference = ordered[0]
        for log in ordered[1:]:
            shifts = []
            for entry in reference["order"]:
                other = next((item for item in log["order"] if item["uid"] == entry["uid"]), None)
                if other and other["index"] != entry["index"]:
                    shifts.append(
                        {"uid": entry["uid"], "from": entry["index"], "to": other["index"]}
                    )
            if shifts:
                verdict["order"][log["file"]] = {"reference": reference["file"], "shifts": shifts}
    elif len(logs) > 1 and any(log["legacy_order"] for log in logs):
        reference = next(log for log in logs if log["legacy_order"])
        for log in logs:
            if log is reference or not log["legacy_order"]:
                continue
            index = {uid: position + 1 for position, uid in enumerate(log["legacy_order"])}
            shifts = []
            for position, uid in enumerate(reference["legacy_order"], 1):
                if uid in index and index[uid] != position:
                    shifts.append({"uid": uid, "from": position, "to": index[uid]})
            if shifts:
                verdict["order"][log["file"]] = {"reference": reference["file"], "shifts": shifts, "source": "legacy"}

    # 2. Состояние юнитов.
    if all(log["has_fingerprint"] for log in logs):
        reference = logs[0]
        for log in logs[1:]:
            shared = [key for key in reference["units"] if key in log["units"]]
            only_reference = sorted(set(reference["units"]) - set(log["units"]))
            only_other = sorted(set(log["units"]) - set(reference["units"]))
            for key in sorted(shared):
                mine, theirs = reference["units"][key], log["units"][key]
                fields = {name: (mine[name], theirs[name]) for name in UNIT_FIELDS if mine[name] != theirs[name]}
                if fields:
                    verdict["unit_differences"].append(
                        {
                            "army": key[0],
                            "id": key[1],
                            "bp": mine["bp"],
                            "reference": reference["file"],
                            "client": log["file"],
                            "fields": fields,
                            "writers": blueprint_writers(reference, mine["bp"]),
                        }
                    )
            if only_reference or only_other:
                verdict["unit_differences"].append(
                    {
                        "army": None,
                        "id": None,
                        "bp": None,
                        "reference": reference["file"],
                        "client": log["file"],
                        "only_in_client": only_other[:20],
                        "only_in_reference": only_reference[:20],
                        "fields": {},
                        "writers": [],
                    }
                )

        # 2b. Виновники по каждому разошедшемуся blueprint: моды, которые его
        # патчат, и порядок их применения у клиентов.
        for difference in verdict["unit_differences"]:
            if not difference.get("bp") or not difference["writers"]:
                continue
            orders = {
                log["file"]: relative_writer_order(log, difference["writers"])
                for log in logs
            }
            difference["writer_order"] = orders
            if len({tuple(value) for value in orders.values()}) > 1:
                difference["culprit_pair"] = sorted({uid for value in orders.values() for uid in value})
                for uid in difference["culprit_pair"]:
                    if uid not in verdict["culprits_with_relative_shift"]:
                        verdict["culprits_with_relative_shift"].append(uid)

        # 3. Агрегаты.
        for label in sorted({label for log in logs for label in log["states"]}):
            values = {log["file"]: log["states"][label]["h"] for log in logs if label in log["states"]}
            if len(set(values.values())) > 1:
                verdict["state_differences"][label] = values

    # 4. Виновники: мод патчит разошедшийся blueprint И стоит в разном порядке.
    candidates = []
    for difference in verdict["unit_differences"]:
        for writer in difference["writers"]:
            if writer not in candidates:
                candidates.append(writer)
    verdict["culprits"] = candidates
    return verdict


def describe(verdict):
    lines = []
    lines.append("игра {}: клиенты {}".format(verdict["game"], ", ".join(verdict["clients"])))
    if not verdict["fingerprint"]:
        lines.append(
            "  отпечатка нет: в игре не было мода-пробы (desync-probe) и мод ниже v29. "
            "Порядок модов можно сравнить по `Active game mods for blueprint loading`, "
            "но состояние юнитов — только с пробой."
        )
    if verdict["desync_beats"]:
        lines.append("  десинки на beat: {}".format(", ".join(str(beat) for beat in verdict["desync_beats"])))

    if verdict["order"]:
        lines.append("  порядок сим-модов РАЗНЫЙ:")
        for file, data in verdict["order"].items():
            source = " (по списку загрузки)" if data.get("source") == "legacy" else ""
            lines.append("    {} против {}{}".format(file, data["reference"], source))
            for shift in data["shifts"]:
                lines.append("      {} {} → {}".format(shift["uid"], shift["from"], shift["to"]))
    elif verdict["fingerprint"]:
        lines.append("  порядок сим-модов одинаков")

    if verdict["unit_differences"]:
        lines.append("  состояние юнитов РАЗОШЛОСЬ: {} записей".format(len(verdict["unit_differences"])))
        for difference in verdict["unit_differences"][:12]:
            if difference["bp"] is None:
                lines.append(
                    "    наборы юнитов: только у {}: {}; только у {}: {}".format(
                        difference["reference"],
                        difference["only_in_reference"][:3] or "—",
                        difference["client"],
                        difference["only_in_client"][:3] or "—",
                    )
                )
                continue
            fields = ", ".join("{} {}≠{}".format(name, pair[0], pair[1]) for name, pair in difference["fields"].items())
            lines.append(
                "    a={} id={} bp={}: {}".format(difference["army"], difference["id"], difference["bp"], fields)
            )
            if difference["writers"]:
                lines.append("      патчат blueprint: {}".format(", ".join(sorted(difference["writers"]))))
            orders = difference.get("writer_order")
            if orders:
                for file, sequence in orders.items():
                    lines.append("      порядок применения у {}: {}".format(file, " → ".join(sequence)))
    elif verdict["fingerprint"]:
        lines.append("  состояние юнитов на старте одинаковое")

    if verdict["state_differences"]:
        for label, values in verdict["state_differences"].items():
            lines.append("  агрегат {} разный: {}".format(label, values))

    if verdict["culprits_with_relative_shift"]:
        lines.append(
            "  ВИНОВНИКИ (патчат разошедшийся blueprint и применяются в разном порядке): {}".format(
                ", ".join(sorted(verdict["culprits_with_relative_shift"]))
            )
        )
    elif verdict["culprits"]:
        lines.append(
            "  кандидаты (патчат разошедшийся blueprint): {}".format(", ".join(verdict["culprits"]))
        )
    elif verdict["order"]:
        lines.append("  порядок разный, но конкретный разошедшийся blueprint в отпечатке не найден")
    return lines


def inspect(log):
    """Самопроверка одного лога: записался ли отпечаток и что в нём."""
    lines = ["игра {}: клиент {}".format(log["game"], log["file"])]
    if not log["has_fingerprint"]:
        lines.append(
            "  отпечатка нет: пробы в игре не было либо вызов не дошёл. Проверьте, что в логе есть "
            "строки `[DESYNC_PROBE]` и что мод-проба включён у всех клиентов."
        )
    else:
        lines.append("  отпечаток есть: {} модов в порядке загрузки".format(len(log["order"])))
        for entry in log["order"]:
            lines.append("    {:>2}. {} v{} ({})".format(entry["index"], entry["uid"], entry["version"], entry["location"]))
        lines.append("  юнитов в дампе: {}".format(len(log["units"])))
        for army in sorted({unit["army"] for unit in log["units"].values()}):
            count = len([unit for unit in log["units"].values() if unit["army"] == army])
            lines.append("    армия {}: {} юнит(ов)".format(army, count))
        if log["end"]:
            lines.append(
                "  итог дампа: mods={} units={} h={}".format(log["end"]["mods"], log["end"]["units"], log["end"]["h"])
            )
        for label, state in sorted(log["states"].items()):
            lines.append("  агрегат {}: tick={} units={} h={}".format(label, state["tick"], state["units"], state["h"]))
    if log["desyncs"]:
        events = ", ".join("beat {} @ {:.1f}s".format(event["beat"], event["time"]) for event in log["desyncs"])
        lines.append("  десинки в этой игре: {}".format(events))
    else:
        lines.append("  десинков в логе нет")
    lines.append(
        "  дальше: этот лог сравнивается с логом второго клиента — "
        "`python3 tools/modfinger.py log_A.log log_B.log`"
    )
    return lines


def recipe(verdict):
    """Короткая инструкция, как воспроизвести расхождение намеренно."""
    if not verdict["order"]:
        return ["порядок модов одинаков — эта причина воспроизведением не подтверждается"]

    steps = [
        "тест воспроизведения (2 клиента, ожидание — Desync at beat 1):",
        "  1) оба клиента: один и тот же набор сим-модов;",
        "  2) на одном клиенте установить N дополнительных модов (любых, лишь бы изменился "
        "их список: от него зависит порядок загрузки), N подобрать так, чтобы порядок стал "
        "как в логе-эталоне;",
        "  3) запустить игру и сверить `[DESYNC_PROBE] order` у обоих клиентов;",
    ]
    if verdict["culprits_with_relative_shift"]:
        steps.append(
            "  4) дальше убирать по одному моду из {}".format(
                ", ".join(sorted(verdict["culprits_with_relative_shift"]))
            )
        )
        steps.append("     пока отпечаток юнитов не совпадёт — последний убранный и есть виновник.")
    else:
        steps.append("  4) убирать моды по одному из набора, пока отпечаток не совпадёт.")
    return steps


def main(argv):
    parser = argparse.ArgumentParser(description="Определить виновника десинка по отпечаткам клиентов")
    parser.add_argument("logs", nargs="+", help="логи клиентов одной игры")
    parser.add_argument("--json", action="store_true", help="машинный вывод")
    args = parser.parse_args(argv)

    missing = [path for path in args.logs if not os.path.isfile(path)]
    if missing:
        for path in missing:
            print("нет файла: {}".format(path), file=sys.stderr)
        return 2

    logs = [read_log(path) for path in args.logs]
    games = {log["game"] for log in logs}
    if len(games) > 1:
        print("логи из разных игр: {}".format(", ".join(sorted(games))), file=sys.stderr)
        return 2

    if len(logs) == 1:
        lines = inspect(logs[0])
        print("\n".join(lines))
        return 0

    verdict = compare(logs)
    if args.json:
        print(json.dumps({"verdict": verdict, "recipe": recipe(verdict)}, indent=2, ensure_ascii=False))
        return 0

    for line in describe(verdict):
        print(line)
    print()
    for line in recipe(verdict):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
