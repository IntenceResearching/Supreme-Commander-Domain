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
categories = {
    ENGINEER = 1,
    SUBCOMMANDER = 2,
    COMMAND = 4,
    STRUCTURE = 10,
    ENGINEERSTATION = 20,
    POD = 40,
    DUMMYUNIT = 80,
}
worldUnits = {}
worldStructures = {}
armyFactionIndex = false
ArmyBrains = {
    [1] = {
        BaseManagers = {},
        GetFactionIndex = function(self) return armyFactionIndex end,
        GetListOfUnits = function(self, cats, needIdle)
            if cats == categories.STRUCTURE then
                return worldStructures
            end
            return worldUnits
        end,
    },
}
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return sourceArmy end }
    end
    if path == "/lua/factions.lua" then
        return {
            Factions = {
                [1] = { Category = "UEF" },
                [2] = { Category = "AEON" },
                [3] = { Category = "CYBRAN" },
                [4] = { Category = "SERAPHIM" },
            },
        }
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
    if category == categories.COMMAND then
        return unit.Kind == "command"
    end
    if category == categories.STRUCTURE then
        return unit.Kind == "structure" or unit.Kind == "hive"
    end
    if category == categories.ENGINEERSTATION then
        return unit.Kind == "hive"
    end
    if category == categories.POD then
        return unit.Kind == "pod"
    end
    if category == categories.DUMMYUNIT then
        return unit.Kind == "dummy"
    end
    if category == categories.ENGINEER then
        -- Real FAF blueprints tag ACUs, SACUs, Hives and Pods with ENGINEER too.
        return unit.Kind == "engineer" or unit.Kind == "subcommander"
            or unit.Kind == "command" or unit.Kind == "hive"
            or unit.Kind == "pod"
    end
    if category == categories.ENGINEER + categories.SUBCOMMANDER then
        return unit.Kind == "engineer" or unit.Kind == "subcommander"
            or unit.Kind == "command" or unit.Kind == "hive"
            or unit.Kind == "pod"
    end
    return false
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
    local bp = {
        TechCategory = options.Tech or 1,
        FactionCategory = options.Faction,
        BlueprintId = options.BlueprintId,
        General = options.FactionName and { FactionName = options.FactionName } or nil,
        CategoriesHash = options.CategoriesHash,
    }
    local unit = {
        Army = options.Army or 1,
        Kind = options.Kind or "engineer",
        EntityId = options.EntityId or 0,
        Blueprint = bp,
        Queue = options.Queue or {},
        Position = options.Position or { 80, 0, 80 },
        Idle = options.Idle ~= false,
        States = {},
        PathOk = options.PathOk ~= false,
        Buildable = options.Buildable,
    }
    function unit:GetBlueprint() return self.Blueprint end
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

            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            -- Pure field engineers only (SACU / subcommander is NOT auto-recruited):
            -- freeT3, insideT2 (already inside, needs no move), and otherT2.
            assert(latestStaffCount(1) == 3)
            assert(moveCalls == 2)
            assert(table.getn(moveTargets) == 2)
            -- v39: parking spots are ring slots around the centre, never the
            -- exact centre point, so two engineers never share a coordinate.
            local seenSlot = {}
            for _, target in pairs(moveTargets) do
                local dx = target[1] - 20
                local dz = target[2] - 20
                local dist = math.sqrt(dx * dx + dz * dz)
                assert(dist > 1 and dist < 13, "parked on the centre ring")
                local key = string.format("%.2f:%.2f", target[1], target[2])
                assert(seenSlot[key] == nil, "two engineers never share a parking slot")
                seenSlot[key] = true
            end
            assert(table.getn(sacu.Queue) == 0, "SACU must never be auto-recruited")
            assert(table.getn(freeT3.Queue) == 1)
            assert(table.getn(insideT2.Queue) == 0)
            assert(table.getn(otherT2.Queue) == 1)
            assert(table.getn(freeT1.Queue) == 0)
            assert(table.getn(busyT3.Queue) == 1)
            assert(table.getn(threads) == 1)

            -- A dead member is pruned and the next-highest free engineer (freeT1) tops up.
            freeT3.Dead = true
            RosterTick()
            assert(latestStaffCount(1) == 3)
            assert(moveCalls == 3)
            assert(table.getn(freeT1.Queue) == 1)
            assert(table.getn(sacu.Queue) == 0)

            -- Domain removal safely clears only the tracked domain moves.
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            assert(clearCalls == 2)
            assert(table.getn(otherT2.Queue) == 0)
            assert(table.getn(freeT1.Queue) == 0)
        """)

    def test_auto_recruit_skips_unavailable_units_while_explicit_staff_exists(self):
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = {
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

            Create({ Active = true, Polygon = {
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

    def test_auto_recruit_excludes_acu_sacu_hive_and_pods_and_parses_string_tech(self):
        lua = self.runtime()
        lua.execute(r"""
            -- Exact game_28255170 scenario: ACU has lowest EntityId=10 and
            -- FAF blueprints store TechCategory as strings ('TECH1'..'TECH3').
            local acu = makeEngineer({
                EntityId = 10, Kind = "command", Tech = "COMMAND",
            })
            local sacu = makeEngineer({
                EntityId = 11, Kind = "subcommander", Tech = "SUBCOMMANDER",
            })
            local hive = makeEngineer({
                EntityId = 12, Kind = "hive", Tech = "TECH2",
            })
            local pod = makeEngineer({
                EntityId = 13, Kind = "pod", Tech = "TECH3",
            })
            local engT1 = makeEngineer({ EntityId = 14, Tech = "TECH1" })
            local engT3 = makeEngineer({ EntityId = 15, Tech = "TECH3" })
            local engT2 = makeEngineer({ EntityId = 16, Tech = "TECH2" })
            worldUnits = { acu, sacu, hive, pod, engT1, engT3, engT2 }

            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            assert(latestStaffCount(1) == 3)
            assert(table.getn(acu.Queue) == 0, "ACU must never be auto-recruited")
            assert(table.getn(sacu.Queue) == 0, "SACU must never be auto-recruited")
            assert(table.getn(hive.Queue) == 0, "Hive station must never be recruited")
            assert(table.getn(pod.Queue) == 0, "Drone pod must never be recruited")
            assert(table.getn(engT3.Queue) == 1)
            assert(table.getn(engT2.Queue) == 1)
            assert(table.getn(engT1.Queue) == 1)

            -- With only 2 slots free if one T1 is absent, string TECH3 & TECH2 beat TECH1.
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            local extraT3 = makeEngineer({ EntityId = 17, Tech = "TECH3" })
            worldUnits = { acu, sacu, engT1, engT3, engT2, extraT3 }
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            assert(table.getn(engT3.Queue) == 1)
            assert(table.getn(extraT3.Queue) == 1)
            assert(table.getn(engT2.Queue) == 1)
            assert(table.getn(engT1.Queue) == 0, "TECH1 yields to TECH3 and TECH2")
        """)

    def test_auto_recruit_prefers_own_faction_and_domain_rebuild_capability(self):
        lua = self.runtime()
        lua.execute(r"""
            -- Army 1 is Cybran (index 3 -> CYBRAN). Domain contains a Cybran T1
            -- mex (urb1103), Cybran T2 PD (urb2301), and upgraded Cybran ED5
            -- shield (urb4207 -> UpgradesFrom urb4206).
            armyFactionIndex = 3
            __blueprints = {
                urb4207 = { General = { UpgradesFrom = "urb4206" } },
                urb4206 = { General = { UpgradesFrom = "urb4205" } },
            }
            local function makeDomainStruct(bpId, x, z)
                local s = {
                    Army = 1,
                    Kind = "structure",
                    Position = { x, 0, z },
                    Blueprint = { BlueprintId = bpId },
                }
                function s:GetPosition() return self.Position end
                function s:GetBlueprint() return self.Blueprint end
                return s
            end
            worldStructures = {
                makeDomainStruct("urb1103", 15, 15),
                makeDomainStruct("urb2301", 18, 15),
                makeDomainStruct("urb4207", 22, 20),
            }

            local foreignAeonT3 = makeEngineer({
                EntityId = 10, Faction = "AEON", Tech = "TECH3",
                Buildable = { uab1103 = true, uab2301 = true, uab4202 = true },
            })
            local foreignUefT3 = makeEngineer({
                EntityId = 11, Faction = "UEF", Tech = "TECH3",
                Buildable = { ueb1103 = true, ueb2301 = true, ueb4202 = true },
            })
            local cybranT1 = makeEngineer({
                EntityId = 12, Faction = "CYBRAN", Tech = "TECH1",
                Buildable = { urb1103 = true },
            })
            local cybranT2 = makeEngineer({
                EntityId = 13, Faction = "CYBRAN", Tech = "TECH2",
                Buildable = { urb1103 = true, urb2301 = true },
            })
            local cybranT3 = makeEngineer({
                EntityId = 14, Faction = "CYBRAN", Tech = "TECH3",
                Buildable = { urb1103 = true, urb2301 = true, urb4206 = true },
            })
            worldUnits = { foreignAeonT3, foreignUefT3, cybranT1, cybranT2, cybranT3 }

            -- Even right inside Create() (before JobsTick), live structures in
            -- the domain bounds steer auto-recruit to own-faction engineers
            -- capable of rebuilding those structures (Cybran T3, T2, T1),
            -- skipping foreign T3 engineers that cannot rebuild Cybran buildings.
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            assert(latestStaffCount(1) == 3)
            assert(table.getn(cybranT3.Queue) == 1, "Cybran T3 (rebuilds all 3) hired")
            assert(table.getn(cybranT2.Queue) == 1, "Cybran T2 (rebuilds 2) hired")
            assert(table.getn(cybranT1.Queue) == 1, "Cybran T1 (own faction + rebuilds 1) hired")
            assert(table.getn(foreignAeonT3.Queue) == 0, "foreign Aeon T3 skipped")
            assert(table.getn(foreignUefT3.Queue) == 0, "foreign UEF T3 skipped")
        """)


    def test_engineers_join_the_nearest_domain_instead_of_the_oldest(self):
        lua = self.runtime()
        lua.execute(r"""
            -- Two hot domains: the older one on the left, the newer one on the
            -- right. Both start empty, so neither is full when the engineers
            -- appear (game_28259025: fifteen domains, engineers idle next to a
            -- fresh zone while the oldest zone pulled them across the map).
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            Create({ Active = true, Polygon = {
                { 60, 0, 60 }, { 80, 0, 60 }, { 80, 0, 80 }, { 60, 0, 80 },
            } })
            assert(latestStaffCount(1) == 0)
            assert(latestStaffCount(2) == 0)

            local nearB1 = makeEngineer({ EntityId = 31, Tech = 2, Position = { 65, 0, 65 } })
            local nearB2 = makeEngineer({ EntityId = 32, Tech = 2, Position = { 66, 0, 66 } })
            local nearB3 = makeEngineer({ EntityId = 33, Tech = 2, Position = { 67, 0, 67 } })
            worldUnits = { nearB1, nearB2, nearB3 }

            RosterTick()

            -- Domain 2 is nearest to all three, so it takes all three even
            -- though domain 1 is older and was scanned first.
            assert(latestStaffCount(2) == 3, "nearest domain hires first")
            assert(latestStaffCount(1) == 0, "older domain must not steal distant engineers")
            for _, target in pairs(moveTargets) do
                assert(math.abs(target[1] - 70) < 0.0001, "walked to the near zone")
                assert(math.abs(target[2] - 70) < 0.0001, "walked to the near zone")
            end

            -- Once the near domain is full, the next idle engineer falls back to
            -- the far one: nearest-first must never leave an engineer unused.
            local nearB4 = makeEngineer({ EntityId = 34, Tech = 2, Position = { 68, 0, 68 } })
            worldUnits = { nearB1, nearB2, nearB3, nearB4 }

            RosterTick()

            assert(latestStaffCount(2) == 3, "near domain stays capped at three")
            assert(latestStaffCount(1) == 1, "far domain hires the leftover")
            assert(table.getn(nearB4.Queue) == 1)
            local movedToOne = false
            for _, target in pairs(moveTargets) do
                local dx = target[1] - 20
                local dz = target[2] - 20
                if math.sqrt(dx * dx + dz * dz) < 13 then
                    movedToOne = true
                end
            end
            assert(movedToOne, "leftover engineer walks to the far domain")
        """)

    def test_equidistant_domains_resolve_to_the_older_one(self):
        lua = self.runtime()
        lua.execute(r"""
            -- Symmetric zones around one engineer: no distance can decide, so the
            -- older domain (lower id) wins and the choice is stable across passes.
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            Create({ Active = true, Polygon = {
                { 70, 0, 10 }, { 90, 0, 10 }, { 90, 0, 30 }, { 70, 0, 30 },
            } })

            local between = makeEngineer({ EntityId = 41, Tech = 2, Position = { 50, 0, 20 } })
            worldUnits = { between }
            RosterTick()

            assert(latestStaffCount(1) == 1, "tie goes to the older domain")
            assert(latestStaffCount(2) == 0)

            RosterTick()
            assert(latestStaffCount(1) == 1, "membership stays stable")
            assert(table.getn(between.Queue) == 1, "one order only, no ping-pong")
        """)

    def test_an_engineer_inside_a_zone_is_never_deferred_away(self):
        lua = self.runtime()
        lua.execute(r"""
            -- A small zone drawn inside a big older one: the engineer stands in
            -- both. Standing inside a zone is the cheapest hire, so the scan that
            -- already contains the engineer keeps it instead of deferring.
            Create({ Active = true, Polygon = {
                { 0, 0, 0 }, { 100, 0, 0 }, { 100, 0, 100 }, { 0, 0, 100 },
            } })
            Create({ Active = true, Polygon = {
                { 40, 0, 40 }, { 50, 0, 40 }, { 50, 0, 50 }, { 40, 0, 50 },
            } })

            local inside = makeEngineer({ EntityId = 51, Tech = 2, Position = { 45, 0, 45 } })
            worldUnits = { inside }
            RosterTick()

            assert(latestStaffCount(1) == 1, "the zone already holding the engineer hires it")
            assert(latestStaffCount(2) == 0)
            assert(table.getn(inside.Queue) == 0, "no walk order: already inside")
        """)


    def test_an_engineer_goes_where_the_broken_building_is(self):
        lua = self.runtime()
        lua.execute(r"""
            -- The complaint behind v37: a zone next to the engineer whose broken
            -- building sits far from its own centre, versus a farther zone whose
            -- damage is next door. The engineer should end up at the work.
            local function makeDomainStruct(bpId, x, z)
                local s = {
                    Army = 1,
                    Kind = "structure",
                    Position = { x, 0, z },
                    Blueprint = { BlueprintId = bpId },
                }
                function s:GetPosition() return self.Position end
                function s:GetBlueprint() return self.Blueprint end
                return s
            end

            worldStructures = {
                makeDomainStruct("ueb1103", 95, 3),   -- inside domain 1, far from its centre (50, 10)
                makeDomainStruct("ueb1103", 5, 85),   -- inside domain 2, next to its centre (15, 75)
            }
            worldUnits = {}

            -- Domain 1: wide strip right in front of the engineer, but its loss
            -- is at the far end. Domain 2: a small zone much farther away whose
            -- loss is a few metres from its centre.
            Create({ Active = true, Polygon = {
                { 0, 0, 0 }, { 100, 0, 0 }, { 100, 0, 20 }, { 0, 0, 20 },
            } })
            Create({ Active = true, Polygon = {
                { 0, 0, 60 }, { 30, 0, 60 }, { 30, 0, 90 }, { 0, 0, 90 },
            } })

            RosterTick()          -- baseline structure snapshot
            worldStructures = {}  -- both buildings destroyed
            RosterTick()          -- two rebuild jobs registered

            local snap = GetJobsSnapshot()
            assert(table.getn(snap.Domains["1"].Jobs) == 1)
            assert(table.getn(snap.Domains["2"].Jobs) == 1)

            local free = makeEngineer({
                EntityId = 71, Tech = 2, Position = { 30, 0, 35 },
                Buildable = { ueb1103 = true },
            })
            worldUnits = { free }

            RosterTick()

            -- Centre distance says domain 1 (32 m) over domain 2 (43 m); the
            -- walk to the work says the other way round (78 m vs 57 m).
            assert(latestStaffCount(2) == 1, "the zone with the work next door hires")
            assert(latestStaffCount(1) == 0, "the near zone with far-away damage does not")
            assert(table.getn(moveTargets) == 1)
            local dx = moveTargets[1][1] - 15
            local dz = moveTargets[1][2] - 75
            assert(math.sqrt(dx * dx + dz * dz) < 13, "walks to a parking slot of that zone")
        """)

    def test_a_fresh_zone_next_to_idle_engineers_still_gets_staffed(self):
        lua = self.runtime()
        lua.execute(r"""
            -- The other side of v37: work waiting must not make a fresh zone
            -- unstaffable. Here the empty zone is clearly closer, while the zone
            -- with a rebuild is far away, so the engineer still joins the empty one.
            local function makeDomainStruct(bpId, x, z)
                local s = {
                    Army = 1,
                    Kind = "structure",
                    Position = { x, 0, z },
                    Blueprint = { BlueprintId = bpId },
                }
                function s:GetPosition() return self.Position end
                function s:GetBlueprint() return self.Blueprint end
                return s
            end

            worldStructures = {
                makeDomainStruct("ueb1103", 2, 2),   -- inside domain 2 only
            }
            worldUnits = {}

            Create({ Active = true, Polygon = {
                { 20, 0, 30 }, { 40, 0, 30 }, { 40, 0, 50 }, { 20, 0, 50 },
            } })                                     -- domain 1: empty, centre (30, 40)
            Create({ Active = true, Polygon = {
                { 0, 0, 0 }, { 20, 0, 0 }, { 20, 0, 20 }, { 0, 0, 20 },
            } })                                     -- domain 2: rebuild waiting, centre (10, 10)

            RosterTick()
            worldStructures = {}
            RosterTick()
            assert(table.getn(GetJobsSnapshot().Domains["2"].Jobs) == 1)

            local free = makeEngineer({
                EntityId = 72, Tech = 2, Position = { 45, 0, 35 },
                Buildable = { ueb1103 = true },
            })
            worldUnits = { free }

            RosterTick()

            -- Empty zone: 16 m to its centre. Working zone: 43 m to its centre
            -- plus 11 m to the loss. The empty one is close enough to win.
            assert(latestStaffCount(1) == 1, "a fresh nearby zone is not starved by distant work")
            assert(latestStaffCount(2) == 0)
            local dx = moveTargets[1][1] - 30
            local dz = moveTargets[1][2] - 40
            assert(math.sqrt(dx * dx + dz * dz) < 13, "parks on that zone's centre ring")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
