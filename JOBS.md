# E4: Jobs — восстановление/строительство зданий (дизайн исполнения)

Цель по заказу: инженер **идёт восстанавливать здание и после работы «сидит в центре
области» домена**; численность ремонтников **может превышать** установленный
`AutoRecruitTarget = 3`; строящееся/ремонтируемое здание получает **всё больше
свободных инженеров до окончания работ**. Дизайн опирается на существующие
механизмы v12: `CheckFreeUnitState`, `CanEngineerHandleTask`/`CanEngineerBuildBlueprint`,
tracked-move-токены, `RosterTick` (каждые 50 тиков), `GetDomainCenter`.

Подтверждённые API FAF (проверены в исходниках игры): `IssueRepair(units, target)`,
`IssueBuildMobile(units, position, blueprintID, table)`, `IssueGuard(units, target)`
(ассист стройки — штатный паттерн AI), `unit:IsBeingBuilt()`,
`unit:GetWorkProgress()`, `unit:GetHealth()`/`GetMaxHealth()`.

## Два варианта из запроса (поэтапно)

### Вариант A — доменный конвейер

1. **Тик ростера** (`RosterTick`, каждые 50 тиков): prune + автонабор + **скан задач**.
2. **«Чек на свободных инженеров»** — `CheckFreeUnitState`: очередь пуста, нет guard,
   нет protected-состояний (`Building/Repairing/Guarding/Upgrading/Capturing/
   Reclaiming/AssistingCommander/AssistMove`), не в AI-реестрах.
3. **«Назначение на конкретный домен»** — инженер становится **воркером задач домена**
   (отдельный пул `domain.JobWorkers`, НЕ `Members`: лимит задач `JobWorkerCap`
   живёт независимо от `AutoRecruitTarget = 3`).
4. **«Команда»** — capability-гейт: `CanEngineerHandleTask(unit, task)`
   (`repair` / `build`+BlueprintId / `move`).
5. **«Проверка: какое здание сломано»** — скан целей (этап 1 ниже): REPAIR — живое
   здание с `hp < max`; REBUILD — пропавшее из снапшота по координатам; ASSIST —
   `IsBeingBuilt(target)`.
6. **«Приказ восстановить здание по коордам»** — tracked-приказ: `IssueRepair` к цели
   или `IssueBuildMobile` по координатам снапшота; токен очереди записывается тем же
   механизмом, что у Staff-мов.
7. **«Вернуться в центр домена»** — после завершения: tracked-move в
   `GetDomainCenter(domain)` (policy = `centre`).

### Вариант B — взять ближайшего, без назначения в домен

1. **Триггер** — есть цель: автоскан (этап 1) либо ручной клик Staff по сломанному
   зданию (якорь задачи).
2. **«Взять ближайшего инженера»** — кандидаты сортируются по
   `DistanceSquared2D(unitPos, цель)`; фильтр — `CheckFreeUnitState` + capability-гейт.
3. **«Не назначая в домен»** — воркер **не** попадает в `Members`/`ExplicitMembers`:
   автонабор и Staff-бухгалтерия его не трогают; о нём знает только `JobByUnit`.
4. **«Приказ построить/восстановить»** — `IssueRepair`/`IssueBuildMobile` + эскалация
   ассистов (этап 4).
5. **«Оставить в идл ИЛИ назначить постоянным»** — по завершению policy:
   `idle` (просто освободить) либо `permanent` (перевести в `Members` +
   `ExplicitMembers` + `EngineerDomainByUnit` — как клик Staff, с `PublishStaff`).

### Рекомендация: гибрид

**B отвечает «откуда брать инженеров»** (ближайший, без привязки к штату),
**A — «как учитывать и куда возвращать»**, эскалация (этап 4) — сквозная политика
для обоих. Ниже — сквозной pipeline, который и реализуется.

## Сквозной pipeline (по этапам)

### Этап 0 — модель данных

```
domain.Jobs[jobKey] = {
    Kind = "repair" | "rebuild" | "assist",
    TargetUnit,            -- для repair/assist (may die → см. этап 6)
    BlueprintId, Position, Yaw,   -- для rebuild (координаты из снапшота)
    Workers = { [unit] = orderToken },
    MaxWorkers,            -- старт1, растёт эскалацией, потолок MaxWorkersPerJob
    LastProgress, LastProgressTick,
}
JobByUnit[unit] = jobKey                     -- обратный индекс
domain.JobWorkersCount                       -- суммарно по домену ≤ JobWorkerCap
DomainStructuresSnapshot[bpKey] = { Position, Yaw, Hp }   -- для REBUILD-диффа
```

Константы (предложение): `JobWorkerCap = 6` (сверх трёх ядровых),
`MaxWorkersPerJob = 4`, `EscalationWindowTicks = 500`, `RepairHealthThreshold = 0.95`.

### Этап 1 — скан целей (внутри `RosterTick`)

1. `GetListOfUnits(categories.STRUCTURE, false)` → фильтр по армии владельца домена
   и зоне (полигон домена + отступ; вопрос №1).
2. **REPAIR**: `GetHealth() < GetMaxHealth() * RepairHealthThreshold` → задача с ключом
   `repair:<EntityId>`.
3. **REBUILD**: снапшот живых структур каждые N тиков; **дифф** «была — стала»:
   пропавший `BlueprintId+Position` → задача `rebuild:<bp>:<x>:<z>`
   (единственный способ узнать уничтоженное без хука на `unit.lua`).
4. **ASSIST**: `IsBeingBuilt(target)` → задача `assist:<EntityId>` (сюда же попадает
   REBUILD после выдачи `IssueBuildMobile` — здание начинает строиться).
5. Дедуп по ключу; цели-сироты (нет ни врагов-признаков, ни прогресса) дропаются.

### Этап 2 — набор воркеров (сверх лимита домена)

Для каждой задачи с `workers < need` (need стартует с 1):
1. Кандидаты — свободные инженеры владельца, исключая: `ExplicitMembers` (явный
   штат Staff неприкосновенен), уже-воркеры задач, `AutoExcluded`.
2. Приоритет кандидатов: (1) не состоит ни в каком домене, (2) авто-члены сверх
   ядра `min(3, доступных)` (вопрос №5), (3) дистанция до цели по `DistanceSquared2D`.
3. Лимиты: суммарно по домену `≤ JobWorkerCap` (**больше, чем установленные 3**);
   на задачу `≤ MaxWorkersPerJob` (внутри эскалации).
4. Capability: `CanEngineerHandleTask(unit, {Type="repair"})` — для rebuild/build
   обязателен `CanEngineerBuildBlueprint(unit, bpId)` (тир-лимиты из движка).

### Этап 3 — выдача приказа (безопасно, по правилам v11+)

Выдача только при `CheckFreeUnitState` = true, иначе пропуск до следующего тика
(никогда не чужую очередь):
1. **REPAIR**: `IssueRepair({unit}, target)` → `ReadUnitCommandQueue` → токен →
   запись в `Workers`. Инженер сам идёт к зданию.
2. **REBUILD**: `IssueBuildMobile({unit}, Position, {BlueprintId}, false)` (сигнатуру
   и yaw проверить при реализации) → задача переходит в `assist` по мере появления
   нового здания в скане.
3. **ASSIST**: `IssueGuard({unit}, targetBuilding)` — штатный ассист-паттерн FAF.
4. Всё через `pcall` + проверка очереди после выдачи (паттерн `TryIssueDomainMove`),
   токен — единственная запись очереди.

### Этап 4 — эскалация («всё большим и большим до окончания»)

Каждый тик ростера для активной задачи:
1. Метрика прогресса: REPAIR — `target:GetHealth()`;
   assist/rebuild — `target:GetWorkProgress()` (0..1).
2. **Progress-based (рекомендуется)**: если за окно `EscalationWindowTicks` прирост
   метрики ≈ 0 (работа стоит: не хватает рук/мешает враг) **и** есть свободный
   кандидат **и** `workers < MaxWorkersPerJob` **и** `JobWorkersCount < JobWorkerCap`
   → добавить ближайшего свободного инженера (этап 3).
3. **Time-ramp (вариант из запроса)**: +1 воркер каждые `EscalationInterval` тиков,
   пока задача жива и не достигнуты потолки — «клик по строящемуся зданию:
   всё больше инженеров, пока не достроится».
4. Оба варианта ограничены `MaxWorkersPerJob` (потолок на одно здание) и
   `JobWorkerCap` (потолок на домен); сверх них — без изменений.

### Этап 5 — завершение и распределение

1. Условия: REPAIR — `hp == max`; assist/rebuild — `GetWorkProgress >= 1`;
   цель исчезла/умерла → см. этап 6.
2. Отмена **только своих** приказов: safe-cancel (очередь содержит лишь наш токен и
   не изменена) — паттерн `CancelOwnedMove`; изменённая очередь не трогается.
3. Распределение воркера (policy, вопрос №2):
   - `idle` (по умолчанию) — освободить, следующий тик снова кандидат;
   - `centre` — tracked-move в `GetDomainCenter(domain)` («сидеть в центре области»);
   - `permanent` — перевести в `Members` + `ExplicitMembers` + `EngineerDomainByUnit`,
     опубликовать Staff-событие (как клик Staff).

### Этап 6 — граничные правила

- **Смерть воркера** — удалить из `Workers`; **смерть REPAIR-цели** — задача сама
  станет `rebuild` на следующем дифф-снапшоте.
- **Клик Staff по воркеру** (назначение в домен) — воркер выбывает из пула задач:
  явный штат важнее (правило кросс-системы).
- **Удаление домена** — safe-cancel всех задач и приказов домена, воркеры → idle.
- **Свободность**: работающий воркер сам становится «не свободным»
  (`Repairing/Guarding` + непустая очередь) — повторный набор его не захватит.
- **Занятые/AI-зарегистрированные/чужие** — отсекаются существующим
  `CheckFreeUnitState` (как в автонаборе).

### Этап 7 — тесты (Lupa, изолированно)

1. Скан: сломанное здание в зоне → задача `repair`, воркер взят, `IssueRepair`
   вызван, токен записан.
2. REBUILD-дифф: пропавший bp → `IssueBuildMobile` по координатам снапшота.
3. Эскалация: нет прогресса → +1 воркер; потолки `MaxWorkersPerJob`/`JobWorkerCap`
   не дают выйти за пределы.
4. Лимит сверх `AutoRecruitTarget`: при 6 воркерах задач автонабор по-прежнему
   держит ядро 3.
5. Завершение → safe-cancel → policy `idle`/`centre`/`permanent`.
6. Изменённая очередь воркера → приказ не выдаётся и не отменяется.
7. Клик Staff по воркеру → выбытие из задачи.

## Открытые вопросы (решить до кода)

1. Зона задач: полигон домена или радиус от центра (+отступ)?
2. Policy по умолчанию: `idle`, `centre` или `permanent`?
3. Значения `JobWorkerCap` / `MaxWorkersPerJob` (предложение 6 / 4).
4. Эскалация: progress-based, time-ramp или гибрид?
5. Брать ли авто-членов домена в воркеры (сверх ядра) или только внешних?
6. Точная сигнатура `IssueBuildMobile` и восстановление yaw из снапшота.
7. Ручной якорь: клик Staff по сломанному зданию запускает задачу? (вариант B)
