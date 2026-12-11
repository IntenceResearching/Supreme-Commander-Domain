"""Isolated Sim-side tests for blueprint-driven task capability gates.

These use Lupa mocks; they do not replace a FAF LuaPlus/game runtime test.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
SIM_SOURCE = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end
categories = { ENGINEER = 1, SUBCOMMANDER = 2 }
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return 1 end }
    end
    error("unexpected import: " .. tostring(path))
end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
    if category == categories.SUBCOMMANDER then
        return unit.Kind == "subcommander"
    end
    if category == categories.ENGINEER then
        return unit.Kind == "engineer"
    end
    return unit.Kind == "engineer" or unit.Kind == "subcommander"
end
LOG = function(message) end
WARN = function(message) end
makeUnit = function(options)
    options = options or {}
    local unit = {
        Army = 1,
        Kind = options.Kind or "engineer",
        Dead = options.Dead == true,
        Buildable = options.Buildable,
        PathOk = options.PathOk ~= false,
    }
    function unit:CanBuild(id)
        self.LastBuildQuery = id
        return type(self.Buildable) == "table" and self.Buildable[id] == true
    end
    function unit:CanPathTo(target) self.PathTarget = target return self.PathOk end
    return unit
end
"""


class TaskCapabilityTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_build_capability_is_blueprint_driven(self):
        lua = self.runtime()
        lua.execute(r"""
            -- A T1 engineer builds its own tier but not a T2 turret.
            local t1 = makeUnit({ Buildable = { ["uel0101"] = true } })
            local ok = CanEngineerBuildBlueprint(t1, "uel0101")
            assert(ok == true)
            local allowed, reason = CanEngineerBuildBlueprint(t1, "ueb2101")
            assert(allowed == false)
            assert(type(reason) == "string" and string.len(reason) > 0)

            -- A field-style engineer only builds part of the structure set.
            local field = makeUnit({ Buildable = { ["ueb0101"] = true } })
            assert(CanEngineerBuildBlueprint(field, "ueb0101") == true)
            assert(CanEngineerBuildBlueprint(field, "ueb9501") == false)

            -- Modded engineers with modded blueprints pass the exact id
            -- through to the engine instead of a hardcoded vanilla list.
            local modded = makeUnit({ Buildable = { ["xrl0001"] = true } })
            assert(CanEngineerBuildBlueprint(modded, "xrl0001") == true)
            assert(modded.LastBuildQuery == "xrl0001")

            -- Non-engineers, dead units and bad ids are rejected.
            local soldier = makeUnit({ Kind = "soldier", Buildable = { ["uel0101"] = true } })
            assert(CanEngineerBuildBlueprint(soldier, "uel0101") == false)
            local dead = makeUnit({ Dead = true, Buildable = { ["uel0101"] = true } })
            assert(CanEngineerBuildBlueprint(dead, "uel0101") == false)
            assert(CanEngineerBuildBlueprint(t1, 42) == false)
        """)

    def test_task_dispatcher_gates_repair_move_and_unknown(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = makeUnit({ Buildable = { ["uel0101"] = true } })

            -- Repair is tier-agnostic; any live engineer may take it.
            local repairOk = CanEngineerHandleTask(engineer, { Type = "repair" })
            assert(repairOk == true)

            -- Move capability reuses the pathfinding gate.
            local moveOk = CanEngineerHandleTask(engineer, {
                Type = "move", Target = { 20, 0, 20 },
            })
            assert(moveOk == true)
            local noTarget = CanEngineerHandleTask(engineer, { Type = "move" })
            assert(noTarget == false)
            local noPath = makeUnit({ PathOk = false })
            assert(CanEngineerHandleTask(noPath, {
                Type = "move", Target = { 20, 0, 20 },
            }) == false)

            -- Build tasks delegate to the blueprint-driven gate.
            local buildAllowed = CanEngineerHandleTask(engineer, {
                Type = "build", BlueprintId = "uel0101",
            })
            assert(buildAllowed == true)
            local buildBlocked = CanEngineerHandleTask(engineer, {
                Type = "build", BlueprintId = "ueb2101",
            })
            assert(buildBlocked == false)

            -- Unknown task types and invalid units are rejected.
            local unknown = CanEngineerHandleTask(engineer, { Type = "dance" })
            assert(unknown == false)
            assert(CanEngineerHandleTask(engineer, "repair") == false)
            local soldier = makeUnit({ Kind = "soldier" })
            assert(CanEngineerHandleTask(soldier, { Type = "repair" }) == false)
            local dead = makeUnit({ Dead = true })
            assert(CanEngineerHandleTask(dead, { Type = "repair" }) == false)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
