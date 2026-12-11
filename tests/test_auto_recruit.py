"""Isolated Sim-side tests for E3 auto-recruit and roster exclusions.

These use Lupa mocks; they do not replace a FAF LuaPlus/game runtime test.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
SIM_SOURCE = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end
sourceArmy = 1
Sync = {}
logs = {}
threads = {}
categories = { ENGINEER = 1, SUBCOMMANDER = 2 }
worldUnits = {}
ArmyBrains = {
    [1] = {
        BaseManagers = {},
        GetListOfUnits = function(self, cats, needIdle) return worldUnits end,
    },
}
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return sourceArmy end }
    end
    error("unexpected import: " .. tostring(path))
end
OkayToMessWithArmy = function(army) return army == 1 or army == 2 end
GetMapSize = function() return 100, 100 end
GetSurfaceHeight = function() return 0 end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
    if category == categories.SUBCOMMANDER then
        return unit.Kind == "subcommander"
    end
    if category == categories.ENGINEER then
        return unit.Kind == "engineer"
    end
    -- The mock represents the ENGINEER + SUBCOMMANDER union as their sum.
    return unit.Kind == "engineer" or unit.Kind == "subcommander"
end
SecureUnits = function(selection)
    local secure = {}
    if type(selection) ~= "table" then selection = { selection } end
    for _, unit in pairs(selection or {}) do
        if IsEntity(unit) and OkayToMessWithArmy(unit.Army) then
            table.insert(secure, unit)
        end
    end
    return secure
end
ForkThread = function(thread) table.insert(threads, thread) end
WaitTicks = function(ticks) assert(ticks == 50) end
moveCalls = 0
clearCalls = 0
moveTargets = {}
IssueMove = function(units, position)
    assert(table.getn(units) == 1)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 0, "IssueMove must not replace pre-existing orders")
    moveCalls = moveCalls + 1
    table.insert(moveTargets, { position[1], position[3] })
    local token = {}
    unit.Queue = {
        {
            _c_object = token,
            commandType = 2,
            x = position[1],
            y = position[2],
            z = position[3],
        },
    }
    return token
end
IssueClearCommands = function(units)
    assert(table.getn(units) == 1)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 1, "only a single tracked order may be cleared")
    clearCalls = clearCalls + 1
    unit.Queue = {}
end
LOG = function(message) table.insert(logs, message) end
WARN = function(message) table.insert(logs, message) end
makeEngineer = function(options)
    options = options or {}
    local unit = {
        Army = options.Army or 1,
        Kind = options.Kind or "engineer",
        EntityId = options.EntityId or 0,
        Blueprint = { TechCategory = options.Tech or 1 },
        Queue = options.Queue or {},
        Position = options.Position or { 80, 0, 80 },
        Idle = options.Idle ~= false,
        States = {},
        PathOk = options.PathOk ~= false,
        Buildable = options.Buildable,
    }
    function unit:GetCommandQueue() return self.Queue end
    function unit:IsIdleState() return self.Idle end
    function unit:IsUnitState(state) return self.States[state] == true end
    function unit:GetGuardedUnit() return self.Guarded end
    function unit:CanPathTo(target) self.PathTarget = target return self.PathOk end
    function unit:GetPosition() return self.Position end
    function unit:CanBuild(id)
        self.LastBuildQuery = id
        return type(self.Buildable) == "table" and self.Buildable[id] == true
    end
    return unit
end
latestStaffCount = function(domainId)
    local events = Sync.FafBaseDomainsE2
    for index = table.getn(events), 1, -1 do
        local event = events[index]
        if event.Action == "staff" and event.Id == domainId then
            return event.Count
        elseif event.Action == "upsert" and event.Domain.Id == domainId then
            return event.Domain.StaffCount
        end
    end
    return -1
end
"""


class AutoRecruitTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_auto_recruit_fills_to_three_with_tier_priority_and_topup(self):
        lua = self.runtime()
        lua.execute(r"""
            local insideT2 = makeEngineer({
                EntityId = 12, Tech = 2, Position = { 15, 0, 15 },
            })
            local busyT3 = makeEngineer({
                EntityId = 15, Tech = 3,
                Queue = { { commandType = 2, x = 1, y = 0, z = 1 } },
            })
            local sacu = makeEngineer({ EntityId = 14, Kind = "subcommander", Tech = 3 })
            local freeT3 = makeEngineer({ EntityId = 13, Tech = 3 })
            local freeT1 = makeEngineer({ EntityId = 11, Tech = 1 })
            local otherT2 = makeEngineer({ EntityId = 20, Tech = 2 })
            worldUnits = { freeT1, otherT2, freeT3, sacu, insideT2, busyT3 }

            Create({ Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            -- Highest tiers first: subcommander, T3, then the lower-id T2
            -- which already stands inside the domain and needs no move.
            assert(latestStaffCount(1) == 3)
            assert(moveCalls == 2)
            assert(table.getn(moveTargets) == 2)
            for _, target in pairs(moveTargets) do
                assert(math.abs(target[1] - 20) < 0.0001)
                assert(math.abs(target[2] - 20) < 0.0001)
            end
            assert(table.getn(sacu.Queue) == 1)
            assert(table.getn(freeT3.Queue) == 1)
            assert(table.getn(insideT2.Queue) == 0)
            assert(table.getn(freeT1.Queue) == 0)
            assert(table.getn(otherT2.Queue) == 0)
            assert(table.getn(busyT3.Queue) == 1)
            assert(table.getn(threads) == 1)

            -- A dead member is pruned and the next-highest free tier tops up.
            freeT3.Dead = true
            RosterTick()
            assert(latestStaffCount(1) == 3)
            assert(moveCalls == 3)
            assert(table.getn(otherT2.Queue) == 1)
            assert(table.getn(freeT1.Queue) == 0)

            -- Domain removal safely clears only the tracked domain moves.
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            assert(clearCalls == 2)
            assert(table.getn(sacu.Queue) == 0)
            assert(table.getn(otherT2.Queue) == 0)
        """)

    def test_auto_recruit_skips_unavailable_units_while_explicit_staff_exists(self):
        lua = self.runtime()
        lua.execute(r"""
            Create({ Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            -- Manual staffing marks the domain as explicitly managed.
            local manual = makeEngineer({ EntityId = 30 })
            AssignSelected({ Position = { 15, 0, 15 } }, { manual })
            assert(latestStaffCount(1) == 1)
            assert(moveCalls == 1)

            local busy = makeEngineer({
                EntityId = 40,
                Queue = { { commandType = 2, x = 1, y = 0, z = 1 } },
            })
            local guarded = makeEngineer({ EntityId = 41 })
            guarded.Guarded = {}
            local platoonUnit = makeEngineer({ EntityId = 42 })
            platoonUnit.PlatoonHandle = {}
            local aiUnit = makeEngineer({ EntityId = 43 })
            ArmyBrains[1].BaseManagers = { { ConstructionEngineers = {} } }
            ArmyBrains[1].BaseManagers[1].ConstructionEngineers[aiUnit] = true
            local enemy = makeEngineer({ EntityId = 44, Army = 2 })
            local soldier = makeEngineer({ EntityId = 45, Kind = "soldier" })
            local working = makeEngineer({ EntityId = 46, Idle = false })
            local freeT3 = makeEngineer({ EntityId = 47, Tech = 3 })
            local noPath = makeEngineer({ EntityId = 48, PathOk = false })
            worldUnits = {
                busy, guarded, platoonUnit, aiUnit, enemy,
                soldier, working, freeT3, noPath,
            }
            table.insert(worldUnits, manual)

            -- Explicit staff blocks auto-recruit entirely.
            RosterTick()
            assert(latestStaffCount(1) == 1)
            assert(moveCalls == 1)

            -- Releasing the explicit member re-arms auto-recruit; only the
            -- genuinely free own engineer is hired (plus the released one,
            -- which was explicit and therefore not excluded).
            AssignSelected({ Position = { 15, 0, 15 } }, { manual })
            assert(latestStaffCount(1) == 0)
            RosterTick()
            assert(latestStaffCount(1) == 2)
            assert(moveCalls == 3)
            assert(table.getn(freeT3.Queue) == 1)
            assert(table.getn(manual.Queue) == 1)
            assert(table.getn(busy.Queue) == 1)
            assert(table.getn(guarded.Queue) == 0)
            assert(table.getn(platoonUnit.Queue) == 0)
            assert(table.getn(aiUnit.Queue) == 0)
            assert(table.getn(enemy.Queue) == 0)
            assert(table.getn(soldier.Queue) == 0)
            assert(table.getn(working.Queue) == 0)
            assert(table.getn(noPath.Queue) == 0)
        """)

    def test_manual_release_of_auto_member_is_not_rehired_immediately(self):
        lua = self.runtime()
        lua.execute(r"""
            local first = makeEngineer({ EntityId = 51, Tech = 1 })
            local second = makeEngineer({ EntityId = 52, Tech = 1 })
            worldUnits = { first, second }

            Create({ Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            assert(latestStaffCount(1) == 2)
            assert(moveCalls == 2)

            -- Manually releasing an auto member must stick.
            AssignSelected({ Position = { 15, 0, 15 } }, { first })
            assert(latestStaffCount(1) == 1)
            assert(table.getn(first.Queue) == 0)

            RosterTick()
            assert(latestStaffCount(1) == 1)
            assert(moveCalls == 2)
            assert(table.getn(first.Queue) == 0)

            -- A new free candidate fills the vacancy, but the excluded unit
            -- is still not taken back.
            local third = makeEngineer({ EntityId = 53, Tech = 2 })
            table.insert(worldUnits, third)
            RosterTick()
            assert(latestStaffCount(1) == 2)
            assert(moveCalls == 3)
            assert(table.getn(third.Queue) == 1)
            assert(table.getn(first.Queue) == 0)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
