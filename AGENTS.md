# AGENTS.md

Инструкция для тех, кто (человек или ИИ-агент) начинает работу в этом репозитории.

## Что это

FAF-мод **Supreme Commander Domain**: игрок отмечает область, инженеры сами чинят,
восстанавливают и улучшают в ней базу. Язык общения и документации — русский; описание
мода в `mod_info.lua` — английское.

## С чего начать

1. [`README.md`](README.md) — что делает мод.
2. Верхние записи [`CHANGELOG.md`](CHANGELOG.md) — что менялось и почему. Читать целиком не нужно.
3. [`docs/TODO.md`](docs/TODO.md) — открытые задачи.
4. [`docs/REQUIREMENTS.md`](docs/REQUIREMENTS.md) — чего нельзя нарушать.
5. Код по карте ниже.

## Структура

| Путь | Что там |
| --- | --- |
| `mod_info.lua`, `hook/`, `lua/` | сам мод; корень репозитория = папка мода |
| `desync-probe/` | отдельный независимый мод для диагностики десинков |
| `tests/` | тесты, см. [`tests/README.md`](tests/README.md) |
| `tools/` | сборка релиза и разбор логов |
| `releases/` | три последние сборки и `SHA256SUMS.txt`; руками не править |
| `docs/` | документация, см. [`docs/README.md`](docs/README.md) |

## Карта кода

| Файл | Роль |
| --- | --- |
| `lua/sim/domain_visual_prototype.lua` | вся логика симуляции: домены, штат, скан, задачи, восстановление |
| `lua/ui/game/domain_visual_prototype.lua` | панель, кнопки, рамки доменов |
| `lua/ui/game/domain_locale.lua` | строки интерфейса |
| `hook/lua/SimCallbacks.lua` | команды UI → Sim |
| `hook/lua/UserSync.lua` | данные Sim → UI |
| `hook/lua/ui/game/gamemain.lua`, `hook/lua/ui/controls/worldview.lua`, `hook/lua/keymap/` | запуск UI, мышь, клавиши |

Sim-файл большой: ищите по именам функций, а не читайте подряд.

- `AutoRecruitForDomain`, `AssignSelected` — набор штата;
- `ScanStructuresForDomain` — что в домене стоит, повреждено или пропало;
- `ProcessJob`, `AssignJobWorker`, `IssueJobOrder` — жизнь задачи;
- `ResolveBuildableBlueprint`, таблица `Cascade` — какой blueprint строить и как улучшать;
- таблица `Approval` — снос владельцем, очереди заводов, приказы, ассисты и мост к PSG;
- `RosterTick`, `RosterTickSlice` — такт.

Комментарии в коде ссылаются на `JOBS.md` и `VAULT.md`: это `docs/design/JOBS.md` и
`docs/publishing/VAULT.md`.

## Правила кода

- **Lua 5.0.1, не 5.1.** Нет `#` и `%` (используйте `table.getn`, `string.len`, `math.mod`);
  не больше 32 upvalue на функцию. Основной sim-файл близок к лимиту локальных переменных:
  новые помощники кладите в таблицы (`Cascade`, `Approval`, `Park`, `ScanMemory`).
- **`EntityId` — строка**, а не число; ключи таблиц — через `Approval.Key`. Моки должны
  повторять типы движка: на числовых id тесты не видели, что снос не работает.
- **Строгие глобалы FAF:** чтение необъявленного имени — ошибка.
- Движковые функции имеют тип `cfunction`: проверяйте через `IsEngineFunction`.
- **Никаких id юнитов и зданий** в коде — только blueprint-данные, категории и `CanBuild`.
- **Детерминизм:** в sim без часов и случайности, порядок обхода там, где он важен, явный.
  Приказы движку — через `pcall`.
- Не перехватывать ручные и чужие приказы инженеров и заводов.
- Искать свой мод по префиксу `uid`, а не по точному значению.

## Проверка

```sh
python3 -m venv .venv
.venv/bin/pip install -r tests/requirements.txt
.venv/bin/python -m unittest discover -s tests
```

Зелёные тесты не доказывают, что мод работает в игре: моки не повторяют движок.
В отчёте разделяйте «проверено тестами» и «проверено в игре».

Баг из игры разбирайте по логу: ищите `Supreme Commander Domain` в `game_*.log`,
найдите нужную задачу (`job rebuild:X:Z`), сверьте поведение blueprint'ов с
[FAForever/fa](https://github.com/FAForever/fa) и добавьте тест, падающий без исправления.
Логи пользователей в репозиторий не коммитить.

## Релиз и Vault

Порядок и правила — [`docs/publishing/VAULT.md`](docs/publishing/VAULT.md). Коротко:
новые `version` и `uid` на каждый релиз, название без версии, в описании видимое
раскрытие участия ИИ и атрибуция, запись в `CHANGELOG.md`,
`python3 tools/build_release.py`.

## Порядок в репозитории

- История изменений — только в `CHANGELOG.md`, не в README.
- Новые документы — в `docs/`, не в корень.
- Не коммитить распакованные копии релизов, логи и временные файлы.
