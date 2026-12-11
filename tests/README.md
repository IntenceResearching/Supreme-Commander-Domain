# Local E3 regression checks

These tests use Lupa's embedded Lua 5.1 runtime with engine/UI mocks. They exercise the isolated Sim roster, `SimCallbacks.lua` registration, Staff-button/world-view routing before the stock handler, one-shot movement for a narrowly eligible explicit selection, and safe queue handling. They are not a substitute for FAF's LuaPlus runtime or an in-game test.

From the repository root:

```sh
python3 -m pip install -r faf-base-domains/tests/requirements.txt
python3 -m unittest discover -s faf-base-domains/tests -v
```

The current 34-test suite covers assignment/toggle/transfer, army/category filtering, duplicate selections, domain/death/capture cleanup, Staff-mode callback routing, guarded movement, rejection of pre-existing orders and known permanent-AI assignments, tracking engine-normalized move coordinates, cancellation only for a sole unchanged tracked Move, preservation of mixed/manual queues, auto-recruit fill/top-up with tier priority and free-unit filtering, manual override and non-rehire of manually released auto members, blueprint-driven build capability plus repair/move/unknown task gates, uid-prefix mod lookup for per-release uids, a Lua 5.0 compatibility lint (`#`/`%` operators are unavailable in FAF's Lua 5.0.1), SecureUnits validator injection with a graceful missing-validator path, staff movement for units already inside the domain to the explicit click point, the E4 job engine (repair lifecycle with return-to-centre, rebuild through the architect journal, external-construction skip, escalation with per-job cap, per-tick budget plus domain worker cap, repair-first slot/worker priority with the rebuild sub-cap (MaxRebuildJobsPerDomain=6), explicit staff eligible as job workers, and Staff anchor delegation with a Sync `Action="jobs"` publish), the jobs metrics UI panel (snapshot rendering, owner filtering, overlay lifecycle) plus the domain-removal snapshot flush, and Lua 5.1 syntax compilation of every mod `.lua` file. `lupa.lua51` is used to stay closer to FAF's Lua 5.0-era syntax than Lupa's default runtime. Game APIs are mocked; native queue/token behavior, pathfinding, multiplayer sync, button layout, and actual gameplay remain unverified.
