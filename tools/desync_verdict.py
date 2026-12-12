#!/usr/bin/env python3
"""Единый определитель десинка: один вердикт по любому набору логов.

Не зависит от нашего мода и от конкретной игры. Складывает три независимых
источника доказательств и печатает один вердикт с указанием, что именно доказано:

  1. ЛОГИ (`desync_scan`) — был ли десинк, на каком beat, разошлись ли суммы на
     beat 0, разошёлся ли порядок загрузки сим-модов и порядок применения файлов,
     которые пишут несколько модов. Работает на любых логах FAF.
  2. МАНИФЕСТЫ (`desync_manifest`) — опционально: если игроки сняли манифесты
     своих папок `mods`, доказывается «одинаковый uid, разные файлы».
  3. ОТПЕЧАТОК (`modfinger`) — опционально: если в логах есть `[SCD_MODFINGER]`
     (пассивный мод Desync Probe, тег `[DESYNC_PROBE]`; старые логи с тегом
     `[SCD_MODFINGER]` читаются так же), доказывается конкретное поле
     конкретного blueprint.

    python3 tools/desync_verdict.py A.log B.log [C.log]
    python3 tools/desync_verdict.py A.log B.log --manifest mine.json his.json
    python3 tools/desync_verdict.py A.log B.log --json

Классы причины называются по убыванию доказанности: содержимое (хеши файлов) →
порядок (строки Hooked) → отпечаток (значения юнитов). Виновник без доказательства
не называется: если данных не хватает, вердикт так и пишет.
"""

import argparse
import importlib.util
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def _load(module_name):
    if module_name in sys.modules:
        return sys.modules[module_name]
    spec = importlib.util.spec_from_file_location(module_name, os.path.join(HERE, module_name + ".py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module


desync_scan = _load("desync_scan")
modfinger = _load("modfinger")
desync_manifest = _load("desync_manifest")


def analyse_logs(paths):
    scans = [desync_scan.scan(path) for path in paths]
    logs = [modfinger.read_log(path) for path in paths]

    game = scans[0]["game"]
    beats = sorted({event["beat"] for scan in scans for event in scan["desync_events"]})
    beat0_mismatch = [
        entry
        for scan in scans
        for entry in scan["checksums"]
        if entry["beat"] == 0 and entry["local"] != entry["remote"]
    ]
    times = [event["time"] for scan in scans for event in scan["desync_events"]]
    first_time = min(times) if times else None
    beat0 = sorted(
        {entry["local"] for scan in scans for entry in scan["checksums"] if entry["beat"] == 0}
    )

    # Порядок загрузки и порядок применения файлов: общий механизм для любой игры.
    conflicts = desync_scan.conflicting_targets(scans) if len(scans) > 1 else {}
    kinds = {}
    for target in conflicts:
        kind = desync_scan.classify_target(target)
        kinds[kind] = kinds.get(kind, 0) + 1

    pair_counter = {}
    for target, chains in conflicts.items():
        kind = desync_scan.classify_target(target)
        for pair in desync_scan.swapped_pairs(chains):
            entry = pair_counter.setdefault(pair, {"count": 0, "kinds": set(), "targets": []})
            entry["count"] += 1
            entry["kinds"].add(kind)
            if len(entry["targets"]) < 5:
                entry["targets"].append(target)

    # Набор и порядок сим-модов: сначала отпечаток (проба или v29+), иначе блок
    # `Active game mods for blueprint loading` — он есть в любом логе.
    comparison = modfinger.compare(logs) if len(logs) > 1 else None
    order_detail = comparison["order"] if comparison else {}
    fingerprint = comparison if comparison and comparison["fingerprint"] else None

    # Набор модов, которые игра реально отправила клиентам.
    sets = {scan["file"]: set(scan["sent_mod_uids"] or []) for scan in scans}
    sets = {name: value for name, value in sets.items() if value}
    mods = {"compared": len(sets) > 1, "only_in": {}, "counts": {}}
    if len(sets) > 1:
        union = set().union(*sets.values())
        for name, value in sets.items():
            mods["counts"][name] = len(value)
            extra = union - value
            if extra:
                mods["only_in"][name] = {"missing_here": sorted(extra)}

    return {
        "game": game,
        "clients": [scan["file"] for scan in scans],
        "desync": {
            "beats": beats,
            "first_time": first_time,
            "beat0_hashes": beat0,
            # Десинк на старте — это либо beat ≤ 1, либо прямое расхождение
            # контрольной суммы уже на beat 0 (движок пишет её до первого тика).
            "diverged_at_start": bool(beat0_mismatch) or (bool(beats) and beats[0] <= 1),
        },
        "order": {"differs": bool(order_detail), "detail": order_detail},
        "mods": mods,
        "application": {
            "targets": {target: {name: list(chain) for name, chain in chains.items()} for target, chains in conflicts.items()},
            "conflicting_targets": len(conflicts),
            "by_kind": kinds,
            "pairs": sorted(
                [
                    {
                        "pair": list(pair),
                        "targets": entry["count"],
                        "kinds": sorted(entry["kinds"]),
                        "examples": entry["targets"],
                    }
                    for pair, entry in pair_counter.items()
                ],
                key=lambda item: (-item["targets"], "bp" not in item["kinds"], item["pair"]),
            )[:10],
        },
        "fingerprint": fingerprint,
    }


def merge_content(verdict, manifest_paths):
    try:
        mine = json.load(open(manifest_paths[0], encoding="utf-8"))
        theirs = json.load(open(manifest_paths[1], encoding="utf-8"))
    except (OSError, ValueError) as error:
        verdict["content"] = {"checked": False, "error": str(error)}
        return verdict

    comparison = desync_manifest.compare_manifests(mine, theirs)
    verdict["content"] = {
        "checked": True,
        "only_mine": comparison["only_mine"],
        "only_theirs": comparison["only_theirs"],
        "different_version": comparison["different_version"],
        "different_content": comparison["different_content"],
    }
    return verdict


def culprits(verdict):
    """Ранжированный список виновников с указанием, чем он доказан."""
    result = []

    fingerprint = verdict.get("fingerprint")
    if fingerprint and fingerprint.get("culprits_with_relative_shift"):
        result.append(
            {
                "mods": fingerprint["culprits_with_relative_shift"],
                "reason": "состояние blueprint разошлось И моды применяются в разном порядке",
                "proof": "отпечаток [DESYNC_PROBE] + строки Hooked",
            }
        )

    content = verdict.get("content") or {}
    if content.get("different_content"):
        result.append(
            {
                "mods": [entry["uid"] for entry in content["different_content"]],
                "reason": "одинаковый uid, разные файлы на диске",
                "proof": "сравнение манифестов (SHA-256)",
            }
        )

    application = verdict.get("application") or {}
    for pair in application.get("pairs", [])[:3]:
        if "bp" in pair["kinds"] or "sim" in pair["kinds"]:
            result.append(
                {
                    "mods": pair["pair"],
                    "reason": "пишут один и тот же файл в разном порядке ({} целей)".format(pair["targets"]),
                    "proof": "строки Hooked у клиентов",
                }
            )

    return result


def describe(verdict):
    lines = []
    desync = verdict["desync"]
    lines.append("ИГРА {}: клиентов в разборе {}".format(verdict["game"], len(verdict["clients"])))
    if desync["beats"]:
        moment = desync["first_time"]
        lines.append(
            "  десинк: beat {}{}".format(
                ", ".join(str(beat) for beat in desync["beats"]),
                " (первый на тике {:,.0f})".format(moment) if moment is not None else "",
            )
        )
    else:
        lines.append("  десинка в логах нет")

    if desync["beat0_hashes"]:
        lines.append("  суммы на beat 0: {}".format(", ".join(desync["beat0_hashes"])))

    if desync["diverged_at_start"]:
        lines.append("  ⇒ состояние разошлось ДО первых приказов (стартовое состояние)")

    single = len(verdict["clients"]) < 2
    if single:
        lines.append("  один клиент: набор и порядок модов сравнивать не с чем — нужен лог второй машины")

    if single:
        pass
    elif verdict["order"]["differs"]:
        lines.append("  порядок загрузки сим-модов РАЗНЫЙ:")
        for file, data in verdict["order"]["detail"].items():
            shifts = ", ".join(
                "{} {}→{}".format(shift["uid"], shift["from"], shift["to"]) for shift in data["shifts"]
            )
            lines.append("    {} против {}: {}".format(file, data["reference"], shifts))
    else:
        lines.append("  порядок загрузки сим-модов одинаков")

    mods = verdict["mods"]
    if single:
        pass
    elif mods["compared"] and mods["only_in"]:
        for file, data in mods["only_in"].items():
            lines.append(
                "  набор модов в игре РАЗНЫЙ: у {} нет {}".format(file, ", ".join(data["missing_here"]))
            )
    elif mods["compared"]:
        lines.append("  набор модов в игре одинаков ({} модов)".format(next(iter(mods["counts"].values()))))

    application = verdict["application"]
    if single:
        pass
    elif application["conflicting_targets"]:
        lines.append(
            "  файлы, которые пишут несколько модов, применены в разном порядке: {} "
            "(bp: {}, sim: {}, ui: {})".format(
                application["conflicting_targets"],
                application["by_kind"].get("bp", 0),
                application["by_kind"].get("sim", 0),
                application["by_kind"].get("ui", 0),
            )
        )
        for target, chains in application["targets"].items():
            kind = desync_scan.classify_target(target)
            if kind == "ui":
                continue
            lines.append("    [{}] {}".format(kind, target))
            for name, chain in chains.items():
                lines.append("      {}: {}".format(name, " → ".join(chain)))

    content = verdict.get("content")
    if content is None:
        lines.append("  содержимое модов: не проверялось (манифесты не переданы)")
    elif not content.get("checked"):
        lines.append("  содержимое модов: манифесты не читаются ({})".format(content.get("error")))
    elif content["different_content"] or content["only_mine"] or content["only_theirs"] or content["different_version"]:
        lines.append("  содержимое модов РАЗНОЕ — см. desync_manifest compare")
    else:
        lines.append("  содержимое модов: набор, версии и файлы совпадают")

    fingerprint = verdict.get("fingerprint")
    if fingerprint is None:
        lines.append("  отпечаток [DESYNC_PROBE]: нет (пробы в игре не было)")
    elif fingerprint["unit_differences"]:
        lines.append("  отпечаток: состояние юнитов РАЗОШЛОСЬ ({} записей)".format(len(fingerprint["unit_differences"])))
        for difference in fingerprint["unit_differences"][:5]:
            if difference["bp"] is None:
                continue
            fields = ", ".join(
                "{} {}≠{}".format(name, pair[0], pair[1]) for name, pair in difference["fields"].items()
            )
            lines.append("    a={} id={} bp={}: {}".format(difference["army"], difference["id"], difference["bp"], fields))
    else:
        lines.append("  отпечаток: состояние юнитов на старте одинаковое")

    ranked = culprits(verdict)
    lines.append("")
    if ranked:
        lines.append("ВИНОВНИКИ (по убыванию доказанности):")
        for index, item in enumerate(ranked, 1):
            lines.append("  {}. {} — {}".format(index, ", ".join(item["mods"]), item["reason"]))
            lines.append("     доказательство: {}".format(item["proof"]))
    else:
        lines.append(
            "ВИНОВНИК НЕ НАЗВАН: данных не хватает. Минимум — логи двух клиентов одной игры; "
            "для точного ответа нужны манифесты (desync_manifest) или мод-проба desync-probe."
        )
    return lines


def next_steps(verdict):
    steps = []
    if not verdict["desync"]["beats"]:
        steps.append("десинка нет: сравнивать нечего; для контроля нужны логи всех клиентов одной игры")
        return steps
    steps.append("1) снять манифесты на обеих машинах: python3 tools/desync_manifest.py make --mods <mods> --out manifest.json")
    steps.append("2) сравнить: python3 tools/desync_manifest.py compare mine.json his.json")
    steps.append("3) поставить всем пассивный мод desync-probe (без опций) и прислать логи: отпечаток назовёт юнит и поле")
    if verdict["application"]["pairs"]:
        top = verdict["application"]["pairs"][0]
        steps.append(
            "4) самая сильная пара по логам: {} × {} — убрать один из них и повторить".format(*top["pair"])
        )
    return steps


def main(argv):
    parser = argparse.ArgumentParser(description="Единый вердикт по десинку (любая игра, любой набор модов)")
    parser.add_argument("logs", nargs="+", help="логи клиентов одной игры")
    parser.add_argument("--manifest", nargs=2, metavar=("MINE", "THEIRS"), help="два манифеста папок mods")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    missing = [path for path in args.logs if not os.path.isfile(path)]
    if missing:
        for path in missing:
            print("нет файла: {}".format(path), file=sys.stderr)
        return 2

    scans = [desync_scan.scan(path) for path in args.logs]
    games = {scan["game"] for scan in scans}
    if len(games) > 1:
        print("логи из разных игр: {}".format(", ".join(sorted(games))), file=sys.stderr)
        return 2

    verdict = analyse_logs(args.logs)
    if args.manifest:
        verdict = merge_content(verdict, args.manifest)

    if args.json:
        payload = {"verdict": verdict, "culprits": culprits(verdict), "next_steps": next_steps(verdict)}
        print(json.dumps(payload, indent=2, ensure_ascii=False, default=list))
        return 0

    for line in describe(verdict):
        print(line)
    print()
    print("ДАЛЬШЕ:")
    for line in next_steps(verdict):
        print("  " + line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
