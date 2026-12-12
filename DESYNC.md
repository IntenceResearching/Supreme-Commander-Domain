# Разбор десинков

Документ фиксирует разбор клиентских логов двух десинков. Правило то же, что и в
остальных документах: **сначала то, что логи доказывают, потом то, что является
гипотезой**. Никакой мод не называется виновником без прямого доказательства в логах.

---

## 1. Игра `28258041` (2026-12-12) — десинк на первом тике, виноват порядок загрузки модов FAF

Карта `faf_coop_operation_rebels_rest.v0002`, coop, три игрока: **MacJoystick**
(хост), **Salo2016**, **Th3_06s3rv4t0r**. Клиент `2026.11.2`, `Game version: 66`,
движок 3841. Логи: `game_28258041.log` (Mac), `game_28258041-2.log` (Salo),
`game_28258041amp.log` (Th3).

### 1.1. Что доказывают логи

Десинк произошёл **до начала игры**, а не в момент создания домена:

```
warning: Checksum for beat 0 mismatched: 106cfdfd383bdcdc67342f5b62825f9e (sim) != 27a608ddb64712fa7ab3f0fe1913fb6a (Salo2016).
warning: Checksum for beat 0 mismatched: 106cfdfd383bdcdc67342f5b62825f9e (sim) != 46db7ee5214cd2a3344277430e3d6b3f (Th3_06s3rv4t0r).
warning: Desync at beat 1 tick 0.20000000298023
```

- Все **три** клиента дали **три разных** контрольных значения уже на beat 0:
  Mac `106cfdfd…` / Salo `27a608dd…` / Th3 `46db7ee5…`. Расхождение — в
  стартовом состоянии симмуляции, до любого действия игрока.
- Первый домен создан на **игровом времени 3:20** (`E2: created rectangular domain 1
  for army 1`), то есть примерно через три минуты после десинка. Создание домена
  физически не могло быть причиной.
- Roguelike-инициализация, карта, армии — совпадают дословно («active for 5 armies»,
  «spawned 24/24 MA12 Striker … at 371,739», «map water coverage 65%»).

### 1.2. Наборы модов одинаковы, а порядок — нет

Все три клиента загрузили **один и тот же** набор из 12 сим-модов с одинаковыми uid
и версиями (включая `supreme_commander_domain_27`, в том числе его
`SimCallbacks`-хук — он есть во всех трёх логах). Но блок
`Active game mods for blueprint loading:` у каждого свой:

| # | MacJoystick (хост) | Salo2016 | Th3_06s3rv4t0r |
| --- | --- | --- | --- |
| 1 | Roguelike Mode | Campaign AI Overhaul | BrewLAN: Penetration |
| 2 | BlackOps: Unleashed | BlackOps: Unleashed | BlackOps: Unleashed |
| 3 | BrewLAN | BrewLAN | BrewLAN |
| 4 | No Unit Cap | No Unit Cap | No Unit Cap |
| 5 | Commander AA cabability | Commander AA cabability | Commander AA cabability |
| 6 | BrewLAN: Penetration | Savers Enforcer | Savers Enforcer |
| 7 | Campaign AI Overhaul | Supreme Commander Domain | Campaign AI Overhaul |
| 8 | Supreme Commander Domain | BrewLAN: Penetration | Supreme Commander Domain |
| 9 | BlackOps: EXUnits | BlackOps: EXUnits | BlackOps: EXUnits |
| 10 | Savers Enforcer | Roguelike Mode | Roguelike Mode |
| 11 | Low Commander Upgrades Costs | Low Commander Upgrades Costs | Low Commander Upgrades Costs |
| 12 | 1.3x Build Range | 1.3x Build Range | 1.3x Build Range |

Последствия этого порядка видны прямо в логах:

- из 32 файлов, которые хукают два и более мода, **17 хукаются в разном порядке**;
- blueprint-патчи применяются в разном порядке: `/units/uaa0310/uaa0310_unit.bp` у Mac
  `roguelikemode → blackopsfaf-unleashed`, у Salo и Th3 — наоборот, то есть итоговые
  характеристики одного и того же ACU на клиентах разные;
- `/lua/defaultunits.lua` у Th3 `brewlan_units/brewair → brewlan`, у остальных
  `brewlan → brewlan_units/brewair` (подмод переопределяет базу в обратную сторону);
- `/lua/simInit.lua` у Mac `coop → roguelike → unleashed → no unit cap`, у Salo и Th3
  `coop → unleashed → no unit cap → roguelike`;
- `/lua/sim/unit.lua` — три разных порядка из пяти хуков;
- `/lua/simcallbacks.lua` у Mac `roguelike → unleashed → faf-base-domains`, у Salo и Th3
  `unleashed → faf-base-domains → roguelike`.

Разное количество установленных мод-папок (347 у Mac, 66 у Salo, 106 у Th3) — это
и есть входные данные для механизма из п. 1.3.

### 1.3. Механизм: известный баг FAF, исправленный в PR #7410 (в игре его ещё нет)

Порядок загрузки сим-модов каждая машина считает **сама**. `Mods.GetGameMods`
(в лобби — и на хосте, и в обработчике `Launch`) строит таблицу выбранных модов,
перебирая `AllMods()` — хеш-таблицу **всех установленных** модов игрока. Моды без
ограничений `before`/`after` остаются в порядке перебора хеша, а он зависит от
размера таблицы, то есть от количества установленных модов. Разные наборы
установленного → разный порядок → разные хуки и blueprint-патчи → разное стартовое
состояние.

Это ровно то, что чинит PR [FAForever/fa#7410](https://github.com/FAForever/fa/pull/7410)
«Make the sim mod load order the same on every machine» (merged 2026-11-15). В его
описании описан тот же симптом: *«Reported case: BlackOps ACUs + Unleashed + EXUnits +
Total Mayhem always desynced at beat 1. The two players' logs show different orders under
"Active game mods for blueprint loading", which also means the hooks ran in a different
order»*.

Релиз игры 3841 вышел **2026-11-13**, то есть за два дня до мержа #7410; более нового
релиза игры на 2026-12-12 нет. Значит, ни у кого в этой игре фикса быть не может —
и наблюдаемый разный порядок это подтверждает (после фикса порядок был бы один и тот
же у всех: моды без ограничений грузятся в порядке убывания uid).

### 1.4. Почему это не наш мод

1. **Тайминг.** Десинк — beat 1, `t = 0.2 s`, контрольные значения расходятся уже на
   beat 0. Доменов в этот момент не существует ни у кого: первый создан на 3:20.
2. **Состояние на старте.** Сим-часть мода при загрузке не создаёт сущностей и не
   правит blueprint-файлы: единственный сим-хук — `/lua/SimCallbacks.lua`, где мод
   добавляет два своих callback'а и оборачивает `ToggleSelfDestruct`/`SelfDestruct`
   (E5). Порядок применения этого хука на результат не влияет — там нет данных.
3. **Версия и файлы.** У всех трёх клиентов `supreme_commander_domain_27` и одинаковый
   набор SCD-хуков (`simcallbacks`, `UserSync`, `gamemain`, `worldview`,
   `misckeyactions`, `keyactions`).
4. **Сравнение поведения.** Набор уникальных сим-строк самого мода совпадает; различия
   в порядке объясняются межмодовым шумом (`E4: ignoring externally started
   construction` идёт вперемешку с чужими строками), а всё после beat 1 в любом случае
   уже разъехалось.

Что остаётся теоретически возможным и требует отдельной проверки (гипотеза, не факт):
одинаковые uid с разным содержимым файлов на диске. В логах видно, что один и тот же
uid печатается с разными авторами (`BlackOps FAF: EXUnits … by Exavier Macbeth,
lt_hawkeye, orangeknight` и `… by Exavier Macbeth`; `Emperor_Penguin` и
`EmperorPenguin` у No Unit Cap) — это признак двух разных копий мода с одним uid. На
вывод из п. 1.3 это не влияет: порядок разъезжается и при полностью одинаковых файлах.

### 1.5. Что делать

Десинк на beat 1 воспроизводится за 1–2 минуты, поэтому проверять дёшево.

1. **Тест-минимум:** coop + Supreme Commander Domain, без остальных сим-модов.
   Ожидание — десинка нет (нашему моду не с чем конфликтовать).
2. **Тест-дубль:** coop + SCD + `BlackOps FAF: Unleashed` + `BlackOps FAF: EXUnits`.
   Ожидание — десинк на beat 1 (случай из описания #7410).
3. **Тест-пара:** coop + SCD + `BrewLAN` + `BrewLAN: Penetration` — проверить пару
   «база + подмод» отдельно.
4. Дальше добавлять моды по одному. Комбинация, в которой порядок перестаёт быть
   одинаковым, и есть непригодная — независимо от того, что это за мод.
5. Практический вывод на сейчас (до релиза игры с #7410): играть либо без
   «конфликтующих» сим-модов, либо с минимальным набором. Обновление клиента не
   помогает — нужен именно новый релиз игровых файлов FAF.

Для проверки в следующем логе достаточно двух grep'ов:

```bash
grep -A 13 "Active game mods for blueprint loading:" game_XXXXXXX.log
grep -n "Desync at beat\|Checksum for beat" game_XXXXXXX.log
```

Если блоки модов у игроков совпадают дословно и в том же порядке — десинк на beat 1
этой причиной не объясняется, и разбор идёт дальше.

---

## 2. Игра `28257497` (2026-12-12, разобрана ранее) — расхождение в середине матча

Два клиента (MacJoystick и Th3_06s3rv4t0r), coop. `Desync at beat 6712`, первое
несовпадение в окне beat 6712…7300 (~671-я секунда игры), то есть **после** почти
11 минут нормальной симуляции.

- Наборы: 13 сим-модов, одинаковые; mesh-blueprints 35/35; сим-хуки 84 против 85
  (единственное отличие — `hook/lua/abilitydefinition.lua` в `blackopsfaf-acus`,
  файл, нужный только UI-коду, — то есть признак **разных папок модов с одним uid**,
  а не сим-расхождения); сим-лог нашего мода 180/180, CAO 474/474.
- Единственное различие в порядке — `/lua/simcallbacks.lua`: у одного клиента
  `faf-base-domains → blackopsfaf-unleashed`, у другого наоборот.
- Раскладка подозрений по этим логам: BlackOps FAF (доказано расхождение файлов при
  одном uid) > BrewLAN (первое появление) > порядок `simcallbacks` > Savers / No Unit
  Cap / Low BO. Наш мод и CAO по логам не при чём.
- Десинк-репорт — не ошибка какой-либо Lua-функции: несовпадение считает
  C++-движок, а Lua только сообщает о нём
  (`lua/ui/uimain.lua:239` → `lua/ui/dialogs/desync.lua:19`). «Найти функцию,
  которая вызвала десинк» в логах невозможно.

**Чем этот случай отличается от игры `28258041`:** там порядок модов почти совпадал и
симуляция 11 минут шла одинаково — это расхождение уровня рантайма. В `28258041`
расходится уже стартовое состояние, и причина доказана: порядок загрузки модов.

---

## 3. Правила разбора, чтобы не повторять ошибок

- Смотреть **последний** блок списка модов, а не первый: в лобби список пересканируется
  много раз (`ModsManager selected/deselected`, `found a mod missing by others
  players` — 1708 строк у хоста — это состояние выбора, а не игры).
- `diff` по сырым строкам бесполезен: UI-строки законно различаются. Сравнивать надо
  сим-часть: `Hooked …`, `Active game mods for blueprint loading`, сим-лог модов.
- `%USER%Sync.lua` и `UserSync.lua` в разных логах — артефакт формата лога, а не
  расхождение.
- Логи разных клиентов обрезаны по-разному (3235 / 8199 / 3234 строк), и это не улика.
- «Игра шла 33 минуты, а игровое время 0 с» — это время загрузки тяжёлого набора
  модов, а не зависание; десинк-диалог при этом показывается сразу после первого тика,
  поэтому «ощущается» он в момент, когда игра только-только стартовала.
