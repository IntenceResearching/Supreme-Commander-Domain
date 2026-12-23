# Первая разведка: Supreme Commander Domain

**Дата:** 2026-12-11

**Стадия этого документа:** первоначальный source-level аудит E1/E2 до реализации E3; его утверждения о visual-only прототипе относятся к тому этапу. Текущий статус — v11 в [`README.md`](../../README.md) и [`PLAN.md`](PLAN.md): добавлены explicit roster и узко gated one-shot `IssueMove`, но v11 ещё не проверен в матче.

## Объём и границы

В checkout нет каталога с точным названием **Campaign AI Overhaul**. Ближайший релевантный материал — `Coop_AI_Mod/` и его исследовательская папка `coop-ai-audit/`. Я прочитал их как соседний источник идей, не как основу/зависимость нового мода. В частности, использованы `coop-ai-audit/engineer-dispatch-recon.md`, `coop-ai-audit/ENGINEER-STAFF-AND-TEMPLATES.md` и заметки о простоях инженеров.

FAF-сравнение в этих заметках опирается на FAF 3841, commit `f643861f1a37c4f7d72d66582d7cd495c442a515`. Это полезная конкретная точка отсчёта, но ещё не подтверждение того, что API и поведение совпадают с целевой сборкой FAF на момент реализации.

## 1. В соседнем коде уже есть часть нужных строительных механизмов

В `Coop_AI_Mod/hook/lua/AI/OpAI/BaseManagerPlatoonThreads.lua` обычный инженерный поток выбирает между расширением базы, условной стройкой, строительством, постоянным factory-assist, завершением недостроенных зданий, обычным assist и патрулём. `BaseManagerAssistThread` применяет `IssueGuard` к строящему инженеру; `AssistConditionalBuild` использует `IssueRepair`. Это подтверждает, что guard/repair — естественные команды для этих операций в существующем campaign-AI пути.

Но этот диспетчер принадлежит **BaseManager миссии**:

- `ConstructionEngineers` — реестр инженеров, зарегистрированных как лидеры обычной стройки, а не полный перечень всех физически свободных инженеров армии.
- Встроенный `BaseManagerSingleEngineerPlatoon` работает по циклу и вызывает вложенные задачи; это не немедленно прерываемый глобальный планировщик.
- Существующие assist-потоки распределяют часть помощи по строительным задачам, но не реализуют игроко-управляемое членство в произвольных областях карты.

Поэтому новый пользовательский домен не должен просто принять `ConstructionEngineers` за «всех свободных» или копировать AI BaseManager как готовый scheduler. Надо отдельно определить жизненный цикл штатного/автоматически зарезервированного инженера и проверять фактическое состояние его команд.

## 2. Текущая перестройка campaign AI не является универсальной

`BaseManagerEngineerThread` перебирает заданные сценарием `LevelNames` и приоритеты структур. `BuildBaseManagerStructure` берёт `Template`, `List`, `UnitNames` и `BuildCounter` из `AIBrain.BaseTemplates`, проверяет `CheckStructureBuildable`, вызывает `eng:CanBuild(category)` и `CanBuildStructureAt`, затем заказывает `BuildStructure` в выбранной точке. Этот путь полезен как доказательство доступных строительных операций, но его список и позиции происходят из шаблонов/групп карты, а не из произвольной пользовательской области.

В этом BaseManager есть отдельный реестр `UnfinishedBuildings`: callbacks сохраняют имя и base при старте контролируемой стройки, а callback завершения снимает метку. Такая схема позволяет вернуть инженера к известной недостроенной структуре. В просмотренных файлах не найден общий журнал каждого принадлежащего игроку здания, который сохранял бы blueprint и координаты при гибели. `KeepAlive`-перестройка условных юнитов — другой механизм, не журнал уничтоженных зданий.

**Ключевое следствие:** универсальное восстановление возможно для постройки, чьи blueprint/позиция известны системе. Для уже существующей базы это можно исследовать через захват исходных данных до уничтожения; для пустой области нужен явный заказ, сохранённый шаблон или иной источник желаемых построек. Сам факт, что область объявлена доменом, не определяет, что строить.

## 3. Как соблюсти нейтральность к модам и тиру

В соседнем коде видны как категорийные проверки `CanBuild(category)`, так и проверка инженера по конкретному runtime `unitToBuild.type`. Это хороший кандидат для модо-нейтральной проверки возможности, а не для списков вида «T1-инженер строит только X»: хранить фактический blueprint конкретной цели и выяснять, может ли выбранный инженер его построить.

При этом пока **не доказано в игре**, что такая проверка одинаково надёжна для всех сторонних blueprint-ов, нестандартных строителей и путей восстановления. Её надо сверить с API целевой версии, а потом проверить на штатных и сторонних юнитах. В любом случае capability-проверка относится к конкретной задаче, а не к приёму инженера в домен.

## 4. UI API: source-level путь найден, world-space маяк ещё не интерактивен

Соседний проект `Coop_AI_Mod/` даёт пример обмена UI↔Sim: `hook/lua/SimPingGroup.lua` хранит ping-группы и вызывает callbacks; `hook/lua/ui/game/objectives2.lua` создаёт UI-кнопки и после выбора отправляет мировые координаты в `SimCallback`; `hook/lua/UserSync.lua` передаёт UI-изменения из `Sync`. Это полезный образец коммуникации, но не готовый домен.

На FAF 3841 найден более прямой кандидат для визуального E2:

- `engine/User.lua` объявляет `UI_DrawCircle`/`UI_DrawLine`, которые нужно вызывать из `WorldView:OnRenderWorld`. `lua/ui/controls/components/WorldViewShapeComponent.lua` включает custom world rendering, а `lua/ui/game/shapes/CircleShape.lua` — готовый persistent circle shape на этой базе.
- `lua/ui/game/worldview.lua:GetWorldViews()` даёт доступ к зарегистрированным views. Локальный UI может рисовать геометрию на каждом клиенте после получения общего события.
- `lua/ui/controls/worldmesh.lua` оборачивает native `WorldMesh`; `lua/ui/game/rallypoint.lua` показывает рабочий паттерн его создания и позиционирования. В `lua/ui/game/commandmeshes.lua` `commandMeshResources.Guard` использует штатные `/meshes/game/Assist_lod0.scm` и `/meshes/game/Assist_albedo.dds`. Проверенный v04 круговой scaffold использовал `CircleShape` и ставил этот Guard/Assist mesh в центр; v05 заменил окружность на сегменты `LineShape`, но клиентский лог показал неверный вызов helper-конструктора и отсутствие отрисовки. v06 передаёт все аргументы напрямую конструктору shape; v07 сохраняет renderer и переносит UI-кнопки вниз-влево. v08 формирует четыре axis-aligned стороны по drag-диагонали; `game_28250860.log` и отчёт пользователя подтверждают основной create/delete путь в игре. Это не проверяет все детали persistent rendering или Assist mesh. v09 поднимает обе UI-кнопки на 18 UI-единиц, чтобы не перекрывали панель выбранного юнита; новое положение ещё нужно проверить в клиенте.
- `lua/SimSync.lua` очищает ephemeral `Sync`-события на sim beat, а `lua/UserSync.lua` получает общую таблицу из Sim. В `keymap/keyactions.lua` зарегистрированы два hotkey-действия без binding по умолчанию; v05 добавил две UI-кнопки, которые не отобразились из-за runtime-ошибки глубины; скриншот v06 подтверждает появление кнопки Delete, а v07–v09 сохраняют нижне-левое расположение, с небольшим подъёмом на v09. Прямой click/hit-test по маяку по-прежнему не реализован.

Это описание API-основано на исходниках, но не доказывает полную игровую работоспособность. Отдельный тест на FAF 3841 с модом v08 и отчёт пользователя подтверждают создание и удаление доменов в проверенном клиенте; они не доказывают, что все участники матча (особенно противник) увидят их, что поведение совпадает на иной ветке FAF или что marker переживёт save/load. Проверка двух клиентов и точной версии обязательна. Прямой клик по world-space маяку не реализован; v08 управляет прямоугольными доменами через drag-диагональ и режимы с hotkeys/UI-кнопками. v09 слегка поднимает кнопки после скриншотной обратной связи; новый зазор нужно проверить в игре.

Состояние домена и проверка разрешений остаются Sim-owned; UI только отправляет намерение и отображает данные. Callback не принимает `army` от клиента: владелец берётся из текущего command source, координаты углов/точки удаления сверяются с размером карты, а Sim принимает только четыре угла axis-aligned прямоугольника минимальной стороны/площади. Удаление использует point-in-polygon для собственных доменов. В v05 runtime-попытке (`game_28250788.log`) пользовательский freehand контур был отклонён как самопересекающийся. `game_28250812.log` относится к v06 и показывает release-time nil арифметику, не являясь тестом v07. Для v08 основной create/delete путь теперь подтверждён отдельным игровым логом и визуальным отчётом пользователя; v09 UI spacing, multiplayer visibility, save/load и прочие edge cases остаются непроверенными.

## 5. Подтверждение: нужно восстанавливать очередь производства фабрики

Пользователь подтвердил, что требуется сохранять **очередь заказов юнитов непосредственно перед гибелью фабрики**, а после восстановления фабрики повторно поставить сохранившиеся заказы. Это теперь часть цели проекта, а не открытая трактовка.

Проверен исходный код FAF 3841, commit `f643861f1a37c4f7d72d66582d7cd495c442a515` (тот же фиксированный snapshot, что использован в соседнем audit):

- В `engine/Sim/Unit.lua` `Unit:GetCommandQueue()` описан как список `UnitCommand`; у build-команд в типе есть `blueprintId`, а у команд — `commandType`, координаты/target и `_c_object` типа `userdata`. В `lua/sim/Unit.lua` sim-wrapper вызывает native `cUnit.GetCommandQueue()` и разрешает `targetId` в сущность. v11 использует `_c_object` для распознавания своего move, но аннотация не обещает equality/stability при повторных вызовах очереди и не описывает per-command cancellation: это остаётся runtime-риск. Форма production queue для фабрики тоже требует игрового теста.
- Важно не перепутать API: `engine/User/UserUnit.lua` документирует UI-метод `UserUnit:GetCommandQueue()` так, что для `FACTORY` он возвращает очередь rally-point, а не production queue. Снимок производства нужно получать на sim-стороне, не из локального UI getter.
- `GetNumBuildOrders(categories.ALLUNITS)` даёт только число заказов. Campaign PBM использует его как проверку занятости фабрики. Диагностика соседнего мода тоже сводит `GetCommandQueue()` к длине; она **не** сохраняет blueprint-ы и порядок. Следовательно, существующий AI-код не обеспечивает требуемое восстановление.
- В `engine/Sim.lua` объявлен `IssueBuildFactory(units, blueprintID, count)` — кандидат для повторной постановки конкретных production orders. В `lua/sim/commands/shared.lua` command mapping различает `BuildFactory` и `BuildMobile`; generic callback для `BuildFactory` не задан, а `lua/sim/commands/distribute-queue.lua` прямо ограничивает общий order-copy non-factory юнитами. Это хороший признак отдельного production-order API, но не тест работы `IssueBuildFactory`, сохранения порядка и append semantics. Готовую функцию копирования общих command queues нельзя считать реализацией восстановления factory queue.
- В `lua/sim/units/FactoryUnit.lua` обычный `FactoryUnit.OnKilled` вызывает `KillUnitBeingBuilt`; его helper убивает недостроенный юнит при уничтожении фабрики. Это подтверждает отдельный крайний случай для **текущего** заказа. Из этой Lua-логики не следует, что происходит со всеми ожидающими заказами: native queue teardown и её доступность в callbacks требуют проверки.
- `lua/sim/Unit.lua` содержит callbacks `OnStartRepeatQueue`/`OnStopRepeatQueue`. UI-сторона `UserUnit` имеет `IsRepeatQueue()`/`ProcessInfo('SetRepeatQueue', ...)`, однако симуляционный getter не подтверждён аннотацией `engine/Sim/Unit.lua`; соседняя диагностика видела `IsRepeatQueue` как `unavailable`. Значит, нельзя пока считать, что режим Repeat надёжно прочитаем или восстановим на sim-стороне. Нужен тест callbacks/состояния на целевой версии.

Пока не найден универсальный Lua callback для каждого изменения production queue. Поллинг симуляцией возможен только как гипотеза: редкий снимок может устареть между последним изменением очереди и гибелью фабрики, а частый scan всех фабрик имеет стоимость. Нужно выяснить, можно ли надёжно обновлять snapshot на каждом заказе/удалении/перестановке, включая игрока, campaign AI и другие моды, до того как фабрика погибла.

**Статус доказательств:** это прочитанный source-level контракт фиксированного FAF snapshot; игровая доступность queue fields, уничтожение очереди, repeat state и повторная постановка пока не проверены. Clone исходников лежал во временном `.cache/fa` и не входит в проектные файлы.

Ссылки на проверенные места того же commit:

- [`UnitCommand` fields](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/Sim/Unit.lua#L56-L64), [Sim `Unit:GetCommandQueue` contract](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/Sim/Unit.lua#L164-L166) и [реализация Lua-wrapper](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L5248-L5264)
- UI [`UserUnit:GetCommandQueue`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/User/UserUnit.lua#L130-L133) и [`IsRepeatQueue`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/User/UserUnit.lua#L266-L278)
- [`IssueBuildFactory`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/Sim.lua#L772-L782)
- [`OnStartRepeatQueue` / `OnStopRepeatQueue`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L3097-L3105)
- [`FactoryUnit.OnKilled` / `KillUnitBeingBuilt`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/units/FactoryUnit.lua#L215-L249)
- [Ограничение generic order-copy для factories](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/commands/distribute-queue.lua#L124-L131)
- [`UI_DrawCircle` / `UI_DrawLine`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/User.lua#L1328-L1369), [`WorldViewShapeComponent`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/controls/components/WorldViewShapeComponent.lua#L38-L75) и [`CircleShape`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/game/shapes/CircleShape.lua#L41-L53)
- [`WorldView:GetWorldViews`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/game/worldview.lua#L354-L375), [`WorldMesh` wrapper](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/controls/worldmesh.lua#L1-L27), [`rallypoint` pattern](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/game/rallypoint.lua#L23-L35) и [штатный Guard/Assist mesh](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/game/commandmeshes.lua#L3-L8)
- [`SimSync` reset и UI sync table](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/SimSync.lua#L45-L60), [`UserSync`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/UserSync.lua#L1-L7), [key-actions registry](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/keymap/keyactions.lua#L1982-L2000)

## 6. Новое требование: одобренный владельцем снос исключает восстановление

Пользователь уточнил lifecycle восстановления: если **текущий владелец живого здания** сам инициирует Ctrl+K/self-destruct или доводит reclaim этого здания до конца, объект считается одобренным к сносу и не должен попасть (или оставаться) в recovery-list домена. Непреднамеренная гибель от врага/среды по-прежнему может быть восстановлена, если сохранено намерение и место допустимо.

Отмена self-destruct/reclaim до фактической потери здания — технический крайний случай: временный marker нельзя принимать за завершённый снос. Очистка такого marker — защитное решение реализации, а не отдельно подтверждённое пользователем требование. Для намеренно снятой фабрики автоматический replacement исключается правилом восстановления здания; сохранение/очистка queue snapshot при возможной ручной замене остаётся отдельным вопросом E6.

Базовое правило — **требование пользователя**; отмена команды, пауза domain tasks и судьба factory queue — детали реализации/политики, а не дополнительные подтверждённые требования.

### Source-level разведка FAF 3841

Статическая проверка исходников commit `f643861f1a37c4f7d72d66582d7cd495c442a515` (changelog/build 3841) уточнила доступные точки наблюдения:

- **Ctrl+K/self-destruct.** В стандартной и hotbuild-карте Ctrl+K вызывает действие `suicide`; UI передаёт `ToggleSelfDestruct` через SimCallback с `owner = GetFocusArmy()` и флагом `noDelay`. Sim-callback проверяет command authority, затем `lua/selfdestruct.lua` запускает пятисекундный countdown, отменяемый повторным Ctrl+K, либо сразу вызывает `unit:Kill()` для no-delay/blueprint `InstantDeathOnSelfDestruct`. Путь и точки отмены видны в [`defaultKeyMap.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/keymap/defaultKeyMap.lua#L147), [`confirmunitdestroy.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/ui/game/confirmunitdestroy.lua#L5-L15), [`SimCallbacks.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/SimCallbacks.lua#L188-L211) и [`selfdestruct.lua`](https://github.com/FAForever/fa/blob/f643861f1a37d72d66582d7cd495c442a515/lua/selfdestruct.lua#L17-L85).
- При истечении countdown локальный поток вызывает `unit:Kill()` без instigator/reason. `Unit.OnKilled` получает `instigator/type`, но стандартный `DoUnitCallbacks('OnKilled')` передаёт callback-ам только сам unit. Поэтому один generic `OnKilled`-callback не доказывает, что причиной был Ctrl+K. Нужны явный per-entity marker/учёт команды до смерти, снятие marker при отмене и отдельная проверка обычной гибели, пока countdown активен. Также проверить мультивыбор и authority/focus army: callback принимает `data.owner`, а `OkayToMessWithArmy` означает разрешённый command source, не обязательно равенство армии-владельца здания. См. [`Unit.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L1650-L1718) и [декларацию `OkayToMessWithArmy`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/Sim.lua#L1141-L1146).
- **Reclaim живого Unit.** `OnStartReclaim`/`OnStopReclaim` вызываются на reclaimer; `OnStopReclaim` получает `target = nil`, когда цель полностью reclaimed. Сам target при завершении получает `OnReclaimed(reclaimer)`, вызывает event callbacks и `Destroy()` (не `OnKilled`). Это даёт отдельный финальный сигнал с reclaimer до удаления; tentative suppression для паузы domain tasks можно вести по start/stop на worker и снимать при отмене. Для owner-only правила проверить `reclaimer.Army == target.Army`, конкурентных reclaimers и точный порядок callbacks в матче. См. [`Unit.lua` reclaim lifecycle](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L885-L1006) и [`AIBrain` reclaim events](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/aibrain.lua#L732-L780).
- **Wreck — другой тип объекта.** Уже погибший wreck обрабатывается как `Prop`: у него отдельный `OnReclaimed(entity)`, затем `Destroy()`. Это не следует смешивать с reclaim живого здания; политика для такого wreck пока открыта. См. [`Prop.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Prop.lua#L113-L131).

Это **только source-level выводы**, не доказательство на матче и не готовая реализация. E1/E5 должны проверить callback order/command authority на целевом non-experimental клиенте; намеренное действие должно быть привязано к entity до cleanup, а отменённое — не оставлять постоянный veto. Открытый крайний случай: reclaim только wreck после непреднамеренной гибели — пользователь ещё не определил, должен ли он отменять pending rebuild.

## 7. Продолжение незавершённой стройки после потери инженера

В FAF 3841 есть прямой AI-паттерн, совпадающий с наблюдением пользователя:

- `AIPlatoonEngineerBehavior` в задаче `FinishUnit` сканирует союзные юниты заданных `BeingBuiltCategories` в радиусе EngineerManager. Кандидат должен иметь `GetFractionComplete() < 1`, пустой `GetGuards()` и не быть `Dead`/destroyed; затем AI выбирает конкретный Unit и выдаёт `IssueRepair` именно на него. См. [`platoon-adaptive-engineer-task.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/aibrains/platoons/platoon-adaptive-engineer-task.lua#L187-L220) и [`FinishUnit` state](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/aibrains/platoons/platoon-adaptive-engineer-task.lua#L930-L957).
- `EngineerTryRepair` ищет уже существующий юнит подходящей категории рядом с заказанной точкой и выдаёт `IssueToUnitRepair`, вместо создания второй структуры. `Unit.OnStartBuild` отдельно комментирует, что callback может относиться к уже существующему “half-done project”. См. [`aiutilities.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/AI/aiutilities.lua#L2200-L2219) и [`Unit.lua`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L2984-L3005).
- Это подтверждает source-level возможность считать незавершённую постройку существующим target-Unit, а не уничтоженной постройкой для E5 rebuild. `GetGuards()` документирован как список юнитов, охраняющих/обслуживающих target; AI использует пустой список как признак, что стройку можно закончить. См. [`Unit:GetGuards`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/engine/Sim/Unit.lua#L215-L223).
- Некоторые blueprint-ы помечены `FASTDECAY`: при низкой доле завершения такая постройка может терять HP, поэтому тестировать нужно несколько значений прогресса и не откладывать очередь таких задач. Проверить конкретную цель по [`Unit.OnStartBeingBuilt`](https://github.com/FAForever/fa/blob/f643861f1a37c4f7d72d66582d7cd495c442a515/lua/sim/Unit.lua#L2457-L2478) и [`FastDecayUnitComponent.lua`](https://github.com/FAForever/fa/blob/f643861f1a37d72d66582d7cd495c442a515/lua/sim/units/components/FastDecayUnitComponent.lua#L6-L53).

Это source-level паттерн campaign AI, не гарантия для всех модов/сценариев и не runtime-тест. Для домена кандидат — незавершённая постройка его армии, у которой не осталось активных строителей; задача должна сохранить ссылку на сам объект и продолжить его текущий прогресс через штатный repair/continue order. Проверить отдельно, как отличать такую цель от upgrade, активного/paused строителя и явной отмены игроком.

## Выводы для дизайна

- Домен — собственная сущность проекта: как минимум армия-владелец, геометрия/центр, состав назначенных инженеров, режим автонабора, список известных восстановительных намерений и связанные с фабриками snapshots их очередей.
- Для фабрики, входящей в домен, нужен snapshot **содержимого и порядка** очереди до уничтожения и однократное восстановление этой очереди после появления новой фабрики. Текущий недостроенный unit и Repeat — отдельные поля/состояния, не выводимые из одного счётчика `GetNumBuildOrders`.
- Назначение инженера в штат не должно зависеть от тира. Для каждого строительного заказа отдельно проверяется возможность построить сохранённый blueprint; для ремонта существующего объекта используется штатная команда ремонта, если она допустима движком.
- Режим без назначенных инженеров должен искать именно пригодных к автоматическому привлечению idle-юнитов и атомарно резервировать их, чтобы два домена не выдали одному инженеру разные задачи. «Визуально стоит» нельзя без проверки отождествлять с «свободен»: важны текущий platoon/задача, база и очередь команд. См. `coop-ai-audit/evidence/engineer-idle-microtest-28243021.md`.
- Погибшую структуру нельзя надёжно восстановить, если до гибели не сохранён её blueprint/центр/ориентация либо если игрок не задал соответствующий заказ. Автоматическое заполнение произвольной пустой области без шаблона не является определённой задачей.
- Незавершённая, но существующая структура — отдельный E4 target, а не E5 rebuild: при отсутствии активного строителя можно продолжать именно её и сохранить фактический прогресс. Не путать отсутствие строителя со смертью объекта.
- Завершённый owner-approved Ctrl+K или reclaim живого здания исключает его из rebuild. Для намеренно снятой фабрики вопрос сохранения/reissue queue snapshot, если владелец позже вручную построит замену, остаётся открытым. Нужно подтвердить owner attribution и отмену команды/reclaim в целевой версии.
- Явная граница и beacon должны быть видны другим клиентам, если это игровое требование. Надо проверить, не скрывает ли их local UI, туман войны или различие focus army; договориться о поведении для союзника/противника и удаления владельца.
- Не встраиваться напрямую в campaign BaseManager как единственный путь: игроко-управляемый проект должен работать в нужном игровом режиме и не зависеть от сценарных `LevelNames`. Campaign AI остаётся источником API/паттернов, а не обязательной зависимостью.

## Что остаётся непроверенным

- Целевая версия FAF и точные модовые хуки, которые следует поддерживать.
- Доступность и семантика команд получения blueprint/capability, ремонта, строительства по координатам, завершения/cancel и регистрации гибели для всех целей.
- Runtime-проверка незавершённой стройки после гибели последнего инженера: остаётся ли Unit доступным, даёт ли пустой `GetGuards()` надёжный признак, продолжает ли `IssueRepair` тот же прогресс, как ведут себя upgrade/paused/cancelled targets и FASTDECAY.
- Восстановление footprint: ориентация, уклон/вода, блокировки, занятое место, захват здания, неполное строительство и повторные смерти.
- Как на целевой сборке надёжно определить, что текущий владелец инициировал Ctrl+K или reclaim **живого** здания, отличить начало/отмену/фактическое удаление и не подавить rebuild от обычного/вражеского урона. Отдельно решить, отменяет ли reclaim уже созданного wreck pending rebuild.
- Надёжное распознавание безопасного idle-инженера и отделение auto-recruit от ручного приказа.
- Остаются runtime-проверки `LineShape`-границы и `WorldMesh` на целевой сборке, полного поведения при масштабе UI/пересоздании world view, совместимости hooks, обзора у союзника и противника и fog-of-war. Лог `game_28250860.log` идентифицирует v08 на FAF 3841 и фиксирует пять созданий прямоугольных доменов и два удаления; пользователь визуально подтвердил создание и удаление. Это подтверждает базовый create/delete путь, но не проверяет сдвинутые на 18 UI-единиц кнопки v09, peer visibility или все детали рендеринга. Тот же лог содержит LazyVar warnings о nil `LayoutHelpers.Top`/`Right`; их причина и связь с модом не установлены. Прямоугольное рисование и режимы удаления не реализуют hit-test/click по маяку.
- Сохранение доменов и восстановительных записей при загрузке сохранения; очистка ссылок при смерти/переподчинении.
- Runtime-форма production queue у sim-фабрики, точка безопасного snapshot-а при enqueue/remove/reorder, сохранение текущего недостроенного заказа, Repeat и точное восстановление без дублей.
- Multiplayer lockstep/desync, конкурентные клики нескольких игроков и корректное поведение в сетевом матче.

Большая часть этой записки основана на статическом чтении файлов репозитория. Для E2 v08 отдельно имеется ограниченное игровое подтверждение создания и удаления доменов; перед расширением до gameplay-прототипа все критические API и lifecycle-предположения, multiplayer-поведение и сохранение состояния всё ещё требуют проверки на целевой FAF-сборке.
