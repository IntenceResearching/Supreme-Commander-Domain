# Тесты

Lupa (Lua 5.1) с моками движка и UI. Это не замена проверке в игре: FAF работает
на Lua 5.0.1 со строгими глобалами.

```sh
python3 -m venv .venv
.venv/bin/pip install -r tests/requirements.txt
.venv/bin/python -m unittest discover -s tests
```

| Файлы | Что проверяют |
| --- | --- |
| `test_lua_syntax`, `test_lua50_*` | синтаксис и ограничения Lua 5.0 (`#`, `%`, порядок `local`, 32 upvalue) |
| `test_domain_jobs`, `test_rebuild_targeting`, `test_tier_cascade`, `test_factory_variants` | задачи ремонта и восстановления, тиры, варианты заводов |
| `test_auto_recruit`, `test_staff_roster`, `test_staffing_ui`, `test_domain_activity`, `test_parking_and_shields`, `test_orders_and_assists`, `test_demolition_and_queue`, `test_task_capability` | штат, UI, стоянка, приказы, снос и очереди |
| `test_hook_resilience`, `test_scan_resilience`, `test_performance_scaling`, `test_sim_determinism`, `test_no_hardcoded_content` | устойчивость, нагрузка, детерминизм, отсутствие id юнитов |
| `test_desync_*`, `test_mod_fingerprint`, `test_modfinger` | инструменты разбора десинков и мод Desync Probe |
| `test_release_archives` | архивы и суммы в `releases/` |
