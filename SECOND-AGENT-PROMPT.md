# Промпт для второго агента: UI-панель метрик jobs (узкая задача)

Скопируйте текст ниже второму агенту. Границы задачи намеренно узкие, чтобы не
пересекаться с сим-кодом.

---

Ты работаешь в клоне репозитория `IntenceResearching/Supreme-Commander-Domain`
(FAF-мод Supreme Commander, Lua 5.0.1!). Твоя УЗКАЯ задача — **UI-панель
статуса/метрик job-движка** в файле `lua/ui/game/domain_visual_prototype.lua`.

## Что уже есть (не трогай)

- Sim-сторона (v13) уже публикует состояние в `Sync.FafBaseDomainsE2` — тот же
  поток, куда идут события `upsert`/`staff`/`remove`. Новое событие:

```lua
{
  Action = "jobs",
  Metrics = {          -- все счётчики кумулятивные
    Scans, StructuresSeen, RepairCreated, RebuildCreated, AssistCreated,
    AnchorCreated, ArchitectSkipped, Completed, Closed, Assigned, Released,
    WorkersLost, Escalations, Resumes, BudgetHits, OrdersIssued,
    JournalEvicted, ExternalTakeovers, HomeMoves,
  },
  Domains = {
    ["1"] = {          -- ключ = tostring(domainId)
      Id = 1,
      JobWorkers = 0,  -- воркеры jobs по домену (лимит 6)
      Jobs = {         -- массив, может быть пустым
        { Key = "repair:table: 0x...", Kind = "repair"|"rebuild"|"assist",
          Workers = 1, Anchor = bool, HasTarget = bool,
          Pos = { x, y, z } },
      },
    },
  },
}
```

- Событие публикуется ТОЛЬКО при изменении жизненного цикла (создание/назначение/
  завершение/эскалация/пропуск), не каждый тик. Последнее состояние также можно
  запросить сим-функциями `GetJobsSnapshot()`/`GetJobsMetrics()`, но в UI-файле
  работай через Sync-поток (как существующие `upsert`/`staff`).
- Поток событий и способ чтения смотри в `hook/lua/UserSync.lua` и в
  `lua/ui/game/domain_visual_prototype.lua` (как обрабатываются `upsert`/`staff`).

## Требования к реализации

1. Панель показывает для КАЖДОГО домена владельца: число задач по типам
   (repair/rebuild/assist), суммарных job-воркеров, флаг anchor-задач; и одну
   общую строку метрик (Assigned/Completed/Escalations/BudgetHits — самые
   полезные для «мерить результат»).
2. Обновление — только из Sync-событий `Action="jobs"` (никаких опросов каждый кадр).
3. Отображение компактное, не перекрывает существующие элементы (границы домена,
   Assist mesh, кнопки Staff/Draw/Delete). Достаточно текстового блока в углу.
4. Включение/выключение — по тому же mechanism/state, что уже использует этот
   UI-файл для других элементов (изучи файл и повтори паттерн).
5. **Жёсткое ограничение Lua 5.0.1 FAF: операторы `#` и `%` ЗАПРЕЩЕНЫ**
   (используй `table.getn`, `string.len` — см. существующий код). Никаких
   `continue`, `+=`, `//`. Линт-тест `tests/test_lua_syntax.py` и
   `tests/test_lua50_compat.py` это проверяют.
6. Тон мода: в описаниях/подсказках UI не перечисляй, «чего нет» — только
   фактическое поведение.

## Проверка и границы

- ЗАПРЕЩЕНО трогать: `lua/sim/**`, `hook/**`, `JOBS.md`, `README.md`, `PLAN.md`,
  `mod_info.lua` — это зона другого агента (конфликты).
- Можно трогать: `lua/ui/game/domain_visual_prototype.lua` и (по желанию)
  добавить/расширить UI-тест в `tests/test_staffing_ui.py`.
- Прогон: `.venv/bin/python -m unittest discover -s tests -q` — все тесты
  (сейчас 28) должны пройти, свой тест добавь, если меняешь поведение UI.
- Работай на текущей ветке репозитория, коммить с описательным сообщением,
  не переименовывай файлы.
- После коммита напиши краткий отчёт: что показывает панель, какие поля
  Sync-событий использует, какие тесты прогнал.
