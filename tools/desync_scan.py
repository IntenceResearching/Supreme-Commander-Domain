#!/usr/bin/env python3
"""Собирает из клиентских логов FAF все десинки и сравнивает клиентов одной игры.

Зачем: десинк-репорт пишет C++-движок, а Lua только показывает диалог, поэтому
«найти функцию» в логе нельзя. Зато можно найти *каждое* событие десинка и
сравнить машины между собой: набор и порядок сим-модов, контрольные суммы на
beat 0, первого разошедшегося beat.

Использование:
    python3 tools/desync_scan.py game_28258041.log game_28258041-2.log ...
    python3 tools/desync_scan.py /path/to/logs/*.log --json

Разбор только читает файлы, ничего не меняет. Логи FAF бывают с CRLF и с
битыми кодировками, поэтому файлы читаются как text с errors="replace".
"""

import argparse
import json
import os
import re
import sys

DESYNC_RE = re.compile(r"warning: Desync at beat (\d+) tick ([\d.]+)")
CHECKSUM_RE = re.compile(
    r"warning: Checksum for beat (\d+) mismatched: ([0-9a-f]+) \((\w+)\) != ([0-9a-f]+) \(([^)]+)\)"
)
MODLINE_RE = re.compile(r'"([^"]+)"\s+(\S+) \((\S+)\)\s+by (.*)$')
SIM_LINE_RE = re.compile(r"\[SIM\]")
REPLAY_ID_RE = re.compile(r"REPLAY ID: (\d+)")
VERSION_RE = re.compile(r"(?:Client|Engine|Game) version: (\S+)")
SESSION_RE = re.compile(r"Session time: (\d+:\d+:\d+)\tGame time: (\d+:\d+:\d+)")
ADDSEARCH_RE = re.compile(r"AddSearchPath: '.*?', mounted as '(/mods/[^']*/)'")
HUMAN_RE = re.compile(r"PlayerOption\t(\d+)")
GAMEMODS_RE = re.compile(r"GpgNetSend\tGameMods\tuids\t(.+)$")
HOOK_RE = re.compile(r"Hooked (\S+) with (\S+)")


def read_lines(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            yield line.replace("\r", "").rstrip("\n")


def scan(path):
    result = {
        "file": os.path.basename(path),
        "game": None,
        "versions": {},
        "desync_events": [],
        "checksums": [],
        "sim_mod_order": [],
        "installed_mod_dirs": 0,
        "last_game_time": None,
        "lines": 0,
        "humans": set(),
        "sent_mod_uids": None,
        "hook_chains": {},
    }

    name_match = re.search(r"game_(\d+)", os.path.basename(path))
    if name_match:
        result["game"] = name_match.group(1)

    in_blueprint_block = False
    block_lines = 0
    mod_dirs = set()

    for index, line in enumerate(read_lines(path), 1):
        result["lines"] = index

        match = REPLAY_ID_RE.search(line)
        if match:
            result["game"] = match.group(1)

        match = VERSION_RE.search(line)
        if match:
            result["versions"].setdefault(line.split(" version:")[0].split(": ")[-1].strip(), match.group(1))

        match = SESSION_RE.search(line)
        if match:
            result["last_game_time"] = match.group(2)

        match = DESYNC_RE.search(line)
        if match:
            result["desync_events"].append({"beat": int(match.group(1)), "time": float(match.group(2)), "line": index})

        match = CHECKSUM_RE.search(line)
        if match:
            result["checksums"].append(
                {
                    "beat": int(match.group(1)),
                    "local": match.group(2),
                    "local_label": match.group(3),
                    "remote": match.group(4),
                    "remote_label": match.group(5),
                    "line": index,
                }
            )

        if "Active game mods for blueprint loading:" in line:
            in_blueprint_block = True
            block_lines = 0
            result["sim_mod_order"] = []
            continue

        if in_blueprint_block:
            if SIM_LINE_RE.search(line):
                continue
            match = MODLINE_RE.search(line)
            if match:
                result["sim_mod_order"].append({"name": match.group(1), "version": match.group(2), "uid": match.group(3)})
                block_lines += 1
                continue
            if not line.strip() or block_lines:
                in_blueprint_block = False

        for human in HUMAN_RE.findall(line):
            result["humans"].add(human)

        match = GAMEMODS_RE.search(line)
        if match:
            result["sent_mod_uids"] = match.group(1).split()

        match = HOOK_RE.search(line)
        if match:
            target, source = match.group(1), match.group(2)
            mod = source
            if "/mods/" in source:
                mod = source.split("/mods/")[1].split("/hook/")[0]
            elif source.startswith("/schook"):
                mod = "FAF(schook)"
            result["hook_chains"].setdefault(target, []).append(mod)

        match = ADDSEARCH_RE.search(line)
        if match:
            mod_dirs.add(match.group(1))

    result["installed_mod_dirs"] = len(mod_dirs)
    result["humans"] = sorted(result["humans"])

    # Имя локального клиента видно из строк проверки: своя сумма помечена (sim),
    # а имя соседа стоит в скобках.
    labels = {entry["local_label"] for entry in result["checksums"] if entry["local_label"] == "sim"}
    peers = {entry["remote_label"] for entry in result["checksums"]}
    result["is_desync_peer"] = bool(labels) and bool(peers)
    result["peers"] = sorted(peers)

    if result["checksums"]:
        first = min(result["checksums"], key=lambda entry: entry["beat"])
        result["first_divergent_beat"] = first["beat"]
    else:
        result["first_divergent_beat"] = None

    return result


def group_by_game(results):
    games = {}
    for item in results:
        games.setdefault(item["game"] or item["file"], []).append(item)
    return games


def classify_target(target):
    """Что за файл: blueprint, сим-код или UI/локализация."""
    lowered = target.lower()
    if lowered.endswith(".bp"):
        return "bp"
    if target.startswith("/lua/ui/") or target.startswith("/loc/") or "keymap" in lowered:
        return "ui"
    return "sim"


def unique_chain(chain):
    """Один мод может перехватывать файл повторно после перемонтирования:
    в цепочке остаётся первое вхождение, порядок сохраняется."""
    seen = set()
    ordered = []
    for mod in chain:
        if mod not in seen:
            seen.add(mod)
            ordered.append(mod)
    return tuple(ordered)


def conflicting_targets(clients):
    """Цели, которые несколько модов применяют в разном порядке.

    Единственная часть состояния, которая может разъехаться при одинаковом
    наборе модов: файл, который пишут два и более мода, применённые в разном
    порядке. Всё остальное у клиентов совпадает по определению.
    """
    targets = set()
    for client in clients:
        targets.update(client["hook_chains"])

    result = {}
    for target in sorted(targets):
        chains = {
            client["file"]: unique_chain(client["hook_chains"].get(target, ()))
            for client in clients
            if target in client["hook_chains"]
        }
        if len(chains) < 2:
            continue
        if max(len(chain) for chain in chains.values()) < 2:
            continue
        if len(set(chains.values())) < 2:
            continue
        result[target] = chains
    return result


def swapped_pairs(chains):
    """Пары модов, относительный порядок которых отличается у клиентов."""
    pair_orders = {}
    for chain in chains.values():
        for first in range(len(chain)):
            for second in range(first + 1, len(chain)):
                key = (chain[first], chain[second])
                pair_orders.setdefault(frozenset(key), set()).add(key)
    return sorted(
        {tuple(sorted(pair)) for pair, orders in pair_orders.items() if len(orders) > 1}
    )


def describe_game(game, clients):
    lines = []
    desync_beats = sorted({event["beat"] for client in clients for event in client["desync_events"]})
    beat0 = sorted({entry["local"] for client in clients for entry in client["checksums"] if entry["beat"] == 0})
    firsts = sorted({entry["local"] for client in clients for entry in client["checksums"] if entry["beat"] == 1})
    comparisons = sum(len(client["checksums"]) for client in clients)

    humans = sorted({human for client in clients for human in client["humans"]})
    lines.append(
        "game {}: {} client(s), людей в игре: {}".format(
            game, len(clients), len(humans) if humans else "неизвестно (лог не хоста)"
        )
    )
    for client in clients:
        events = ", ".join("beat {} @ {:.1f}s".format(e["beat"], e["time"]) for e in client["desync_events"]) or "—"
        lines.append(
            "  {:<24} десинк: {:<46} сим-модов: {:<3} папок /mods: {:<4} игра до {}".format(
                client["file"], events, len(client["sim_mod_order"]),
                client["installed_mod_dirs"], client["last_game_time"] or "?"
            )
        )

    sent = next((client["sent_mod_uids"] for client in clients if client["sent_mod_uids"]), None)
    if sent:
        lines.append("  хост отправил в игру {} uid".format(len(sent)))
        for client in clients:
            mounted = {mod["uid"] for mod in client["sim_mod_order"]}
            missing = sorted(set(sent) - mounted)
            extra = sorted(mounted - set(sent))
            if missing or extra:
                lines.append(
                    "    {:<24} не смонтировано: {} | лишнее: {}".format(
                        client["file"], ", ".join(missing) or "—", ", ".join(extra) or "—"
                    )
                )

    # Порядок загрузки сим-модов сравниваем всегда: он влияет на состояние даже
    # тогда, когда до десинка в этой игре дело не дошло.
    orders = [tuple(mod["uid"] for mod in client["sim_mod_order"]) for client in clients]
    order_differs = len(clients) > 1 and len({order for order in orders if order}) > 1
    if order_differs:
        reference = clients[0]
        reference_index = {mod["uid"]: i + 1 for i, mod in enumerate(reference["sim_mod_order"])}
        lines.append("  ⚠ порядок сим-модов РАЗНЫЙ (эталон — {}):".format(reference["file"]))
        for client in clients[1:]:
            index = {mod["uid"]: i + 1 for i, mod in enumerate(client["sim_mod_order"])}
            moved = [
                "{} {}→{}".format(uid, reference_index[uid], index[uid])
                for uid in reference_index
                if uid in index and reference_index[uid] != index[uid]
            ]
            lines.append("    {:<24} {}".format(client["file"], ", ".join(moved) or "порядок совпал"))
    elif len(clients) > 1 and all(orders):
        lines.append("  порядок сим-модов одинаков")

    # Порядок применения файлов, которые пишут несколько модов: работает для
    # любой игры по обычным строкам `Hooked`, отпечаток мода для этого не нужен.
    conflicts = conflicting_targets(clients)
    pair_counter = {}
    for target, chains in conflicts.items():
        kind = classify_target(target)
        for pair in swapped_pairs(chains):
            entry = pair_counter.setdefault(pair, {"count": 0, "kinds": set()})
            entry["count"] += 1
            entry["kinds"].add(kind)

    if conflicts:
        kinds = {}
        for target in conflicts:
            kinds[classify_target(target)] = kinds.get(classify_target(target), 0) + 1
        lines.append(
            "  порядок применения разошёлся у {} целей (bp: {}, sim: {}, ui: {})".format(
                len(conflicts), kinds.get("bp", 0), kinds.get("sim", 0), kinds.get("ui", 0)
            )
        )
        if desync_beats:
            for target, chains in conflicts.items():
                if classify_target(target) == "ui":
                    continue
                lines.append("    [{0}] {1}".format(classify_target(target), target))
                for file, chain in chains.items():
                    lines.append("      {:<24} {}".format(file, " → ".join(chain)))
        ranked = sorted(
            pair_counter.items(),
            key=lambda item: (-item[1]["count"], "bp" not in item[1]["kinds"], item[0]),
        )
        if ranked:
            lines.append("  пары с разным относительным порядком (сильнее сверху):")
            for (first, second), data in ranked[:10]:
                marks = "+".join(sorted(data["kinds"]))
                lines.append("    {} × {} — целей: {} ({})".format(first, second, data["count"], marks))

    if not desync_beats:
        if comparisons:
            lines.append("  → десинка нет (несовпадений сумм: {})".format(comparisons))
        else:
            lines.append(
                "  → десинка нет, и несовпадений сумм не было: сравнивать было не с кем "
                "(в логе нет второго человеческого клиента)"
            )
        return lines

    lines.append("  beat-0 суммы: {}".format(", ".join(beat0) if beat0 else "сравнения не было"))
    if firsts:
        lines.append("  beat-1 суммы: {}".format(", ".join(firsts)))
    lines.append("  десинки на beat: {}".format(", ".join(str(b) for b in desync_beats)))
    lines.append("  несовпадений сумм: {}".format(comparisons))

    if beat0 and len(set(beat0)) > 1:
        lines.append("  → расхождение стартового состояния (beat 0 разный)")
        if order_differs:
            lines.append("    и порядок сим-модов при этом разный — сходится с FAF PR #7410")
    elif desync_beats and desync_beats[0] <= 1:
        lines.append("  → расхождение на первом тике")
    else:
        lines.append("  → расхождение по ходу матча (beat {})".format(desync_beats[0]))
    return lines


def main(argv):
    parser = argparse.ArgumentParser(description="Собрать все десинки из клиентских логов FAF")
    parser.add_argument("logs", nargs="+", help="пути к game_*.log")
    parser.add_argument("--json", action="store_true", help="машинный вывод")
    args = parser.parse_args(argv)

    missing = [path for path in args.logs if not os.path.isfile(path)]
    if missing:
        for path in missing:
            print("нет файла: {}".format(path), file=sys.stderr)
        return 2

    results = [scan(path) for path in args.logs]

    if args.json:
        print(json.dumps(results, indent=2, ensure_ascii=False))
        return 0

    games = group_by_game(results)
    for game in sorted(games):
        for line in describe_game(game, games[game]):
            print(line)
        print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
