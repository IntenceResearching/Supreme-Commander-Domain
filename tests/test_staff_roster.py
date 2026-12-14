"""Isolated Sim-side tests for E3 roster ownership and lifecycle.

These use Lupa mocks; they do not replace a FAF LuaPlus/game runtime test.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
SIM_SOURCE = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()
SIM_CALLBACK_SOURCE = (ROOT / "hook/lua/SimCallbacks.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end
sourceArmy = 1
Sync = {}
logs = {}
threads = {}
categories = { ENGINEER = 1, SUBCOMMANDER = 2 }
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return sourceArmy end }
    elseif path == "/mock-mod/lua/sim/domain_visual_prototype.lua" then
        return simPrototype
    end
    error("unexpected import: " .. tostring(path))
end
OkayToMessWithArmy = function(army) return army == 1 or army == 2 end
GetMapSize = function() return 100, 100 end
GetSurfaceHeight = function() return 0 end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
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
IssueMove = function() error("roster registration must not issue movement") end
IssueClearCommands = function() error("roster registration must not clear unit orders") end
LOG = function(message) table.insert(logs, message) end
WARN = function(message) table.insert(logs, message) end
"""


SAFE_MOVE_MOCKS = r"""
ArmyBrains = { [1] = { BaseManagers = {} } }
moveCalls = 0
clearCalls = 0
lastMovePosition = false
IssueMove = function(units, position)
    assert(table.getn(units) == 1)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 0, "IssueMove must not replace pre-existing orders")
    moveCalls = moveCalls + 1
    local token = {}
    lastMovePosition = { position[1], position[2], position[3] }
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
makeMoveTestEngineer = function(position)
    local unit = {
        Army = 1,
        Kind = "engineer",
        Queue = {},
        Position = position,
        Idle = true,
        States = {},
    }
    function unit:GetCommandQueue() return self.Queue end
    function unit:IsIdleState() return self.Idle end
    function unit:IsUnitState(state) return self.States[state] == true end
    function unit:GetGuardedUnit() return self.Guarded end
    function unit:CanPathTo(target) self.PathTarget = target return true end
    function unit:GetPosition() return self.Position end
    return unit
end
"""


class StaffRosterTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_selected_engineers_toggle_and_transfer_between_owned_domains(self):
        lua = self.runtime()
        lua.execute(r"""
            local rectangleA = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            }
            local rectangleB = {
                { 40, 0, 40 }, { 60, 0, 40 }, { 60, 0, 60 }, { 40, 0, 60 },
            }
            Create({ Active = true, Polygon = rectangleA })
            Create({ Active = true, Polygon = rectangleB })

            engineerA = { Army = 1, Kind = "engineer" }
            engineerB = { Army = 1, Kind = "subcommander" }
            enemyEngineer = { Army = 2, Kind = "engineer" }
            soldier = { Army = 1, Kind = "soldier" }

            local function latestStaffCount(domainId)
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

            -- Mixed selections are filtered; a duplicate entity is counted once.
            AssignSelected({ Position = { 15, 0, 15 } }, {
                engineerA, engineerB, enemyEngineer, soldier, engineerA,
            })
            assert(latestStaffCount(1) == 2)
            assert(latestStaffCount(2) == 0)
            assert(table.getn(threads) == 1)

            -- Clicking the same domain toggles that selected engineer out.
            AssignSelected({ Position = { 15, 0, 15 } }, { engineerA })
            assert(latestStaffCount(1) == 1)

            -- Explicitly assigning to a second domain transfers, never duplicates.
            AssignSelected({ Position = { 45, 0, 45 } }, { engineerB })
            assert(latestStaffCount(1) == 0)
            assert(latestStaffCount(2) == 1)

            -- A different command-source army cannot alter this player's roster.
            sourceArmy = 2
            local beforeEvents = table.getn(Sync.FafBaseDomainsE2)
            AssignSelected({ Position = { 45, 0, 45 } }, { engineerB })
            assert(table.getn(Sync.FafBaseDomainsE2) == beforeEvents)
        """)

    def test_explicit_idle_engineer_moves_and_owned_move_is_safely_cancelled(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = makeMoveTestEngineer({ 80, 0, 80 })

            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(moveCalls == 1)
            assert(lastMovePosition[1] == 15 and lastMovePosition[3] == 15)
            assert(table.getn(engineer.Queue) == 1)
            assert(engineer.Queue[1].commandType == 2)

            -- Removing this member clears only the single move created by Staff.
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(clearCalls == 1)
            assert(table.getn(engineer.Queue) == 0)

            -- Domain removal performs the same safe cleanup for its own move.
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(moveCalls == 2)
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            assert(clearCalls == 2)
            assert(table.getn(engineer.Queue) == 0)
        """)

    def test_tracked_move_uses_actual_queue_target_when_engine_normalizes_it(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            IssueMove = function(units, position)
                assert(table.getn(units) == 1)
                local unit = units[1]
                assert(table.getn(unit.Queue) == 0)
                moveCalls = moveCalls + 1
                local token = {}
                unit.Queue = {
                    {
                        _c_object = token,
                        commandType = 2,
                        x = position[1] + 0.1,
                        y = position[2],
                        z = position[3] - 0.1,
                    },
                }
            end

            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = makeMoveTestEngineer({ 80, 0, 80 })
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })

            assert(moveCalls == 1)
            assert(math.abs(engineer.Queue[1].x - 15.1) < 0.0001)
            assert(math.abs(engineer.Queue[1].z - 14.9) < 0.0001)

            -- Cleanup identifies the issued order using the queue's actual target.
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(clearCalls == 1)
            assert(table.getn(engineer.Queue) == 0)
        """)

    def test_manual_orders_are_never_cleared_or_overwritten_by_staffing(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = makeMoveTestEngineer({ 80, 0, 80 })
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(moveCalls == 1 and table.getn(engineer.Queue) == 1)

            -- Simulate a player appending a separate order after the domain move.
            local manualOrder = {
                _c_object = {}, commandType = 2, x = 70, y = 0, z = 70,
            }
            table.insert(engineer.Queue, manualOrder)
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })

            assert(clearCalls == 0)
            assert(table.getn(engineer.Queue) == 2)
            assert(engineer.Queue[2] == manualOrder)
        """)

    def test_engineer_with_existing_queue_is_registered_but_not_reordered(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = makeMoveTestEngineer({ 80, 0, 80 })
            local manualOrder = {
                _c_object = {}, commandType = 2, x = 70, y = 0, z = 70,
            }
            engineer.Queue = { manualOrder }

            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })

            assert(moveCalls == 0)
            assert(clearCalls == 0)
            assert(table.getn(engineer.Queue) == 1)
            assert(engineer.Queue[1] == manualOrder)
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Id == 1 and latest.Count == 1)
        """)

    def test_idle_engineer_registered_with_ai_permanent_assist_is_not_retasked(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = makeMoveTestEngineer({ 80, 0, 80 })
            local manager = { PermanentAssisters = {} }
            manager.PermanentAssisters[engineer] = true
            ArmyBrains[1].BaseManagers = { manager }

            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(moveCalls == 0)
            assert(clearCalls == 0)
            assert(table.getn(engineer.Queue) == 0)
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Id == 1 and latest.Count == 1)
        """)

    def test_sim_callback_hook_registers_domain_and_staff_callbacks(self):
        lua = self.runtime()
        lua.globals().simPrototype = lua.table_from({
            "Create": lua.globals().Create,
            "RemoveAtPosition": lua.globals().RemoveAtPosition,
            "AssignSelected": lua.globals().AssignSelected,
            # v32: the panel's Staff button routes through this entry point.
            "AssignSelectionToDomain": lua.globals().AssignSelected,
        })
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
            }
            Callbacks = {}
            engineer = { Army = 1, Kind = "engineer" }
        """)
        lua.execute(SIM_CALLBACK_SOURCE)
        lua.execute(r"""
            assert(type(Callbacks.FafBaseDomainsE2Create) == "function")
            assert(type(Callbacks.FafBaseDomainsE2Remove) == "function")
            -- v32: manual staffing is back on top of the automatic roster, so
            -- the hook registers the entry point again.
            assert(type(Callbacks.FafBaseDomainsE3Staff) == "function")

            Callbacks.FafBaseDomainsE2Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "upsert")
            assert(latest.Domain.Id == 1)

            -- The engine appends the selection as the second callback argument;
            -- the hook hands it to Sim together with SecureUnits.
            Callbacks.FafBaseDomainsE3Staff({ Position = { 15, 0, 15 } }, { engineer })
            local staffed = false
            for index = 1, table.getn(Sync.FafBaseDomainsE2) do
                local event = Sync.FafBaseDomainsE2[index]
                if event.Action == "staff" and event.Id == 1 and event.Count == 1 then
                    staffed = true
                end
            end
            assert(staffed, "the Staff callback must assign the selection to the domain")
        """)

    def test_the_hook_leaves_the_self_destruct_entry_to_the_sim_module(self):
        """v54: the wrapper moved into the Sim module.

        This chunk cannot reach FAF's local DoCallback (strict globals killed every
        roster slice in game_28266675.log), and a second mod hooking the same file
        can replace anything installed here, so the module owns and re-asserts it.
        """
        lua = self.runtime()
        lua.execute(r"""
            originals = 0
            simPrototype = {
                Create = function() end,
                RemoveAtPosition = function() end,
                MarkOwnerSelfDestruct = function() end,
            }
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
            }
            Callbacks = {}
            Callbacks.ToggleSelfDestruct = function(data, units)
                originals = originals + 1
                return "faf-result"
            end
            fafSelfDestruct = Callbacks.ToggleSelfDestruct
        """)
        lua.execute(SIM_CALLBACK_SOURCE)
        result = lua.execute(r"""
            return Callbacks.ToggleSelfDestruct({ owner = 1 }, { {}, {} })
        """)
        self.assertEqual(result, "faf-result",
                         "E5 must never stand between FAF and its own handling")
        self.assertEqual(lua.globals().originals, 1)
        self.assertTrue(lua.execute("return Callbacks.ToggleSelfDestruct == fafSelfDestruct"),
                        "the hook must not install a second wrapper (it would double-mark)")

    def test_sim_callback_hook_matches_uid_prefix_only(self):
        lua = self.runtime()
        lua.globals().simPrototype = lua.table_from({
            "Create": lua.globals().Create,
            "RemoveAtPosition": lua.globals().RemoveAtPosition,
            "AssignSelected": lua.globals().AssignSelected,
        })

        # An unrelated mod uid must not register this mod's callbacks.
        lua.execute(r"""
            __active_mods = {
                { uid = "some_other_mod", location = "/mock-mod" },
            }
            Callbacks = {}
        """)
        lua.execute(SIM_CALLBACK_SOURCE)
        lua.execute(r"""
            assert(Callbacks.FafBaseDomainsE2Create == nil)
            assert(Callbacks.FafBaseDomainsE2Remove == nil)
            assert(Callbacks.FafBaseDomainsE3Staff == nil)
        """)

        # Future Vault releases only change mod_info.lua: the uid gains a
        # version suffix while the hooks keep matching by stable prefix.
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_13", location = "/mock-mod" },
            }
            Callbacks = {}
        """)
        lua.execute(SIM_CALLBACK_SOURCE)
        lua.execute(r"""
            assert(type(Callbacks.FafBaseDomainsE2Create) == "function")
            assert(type(Callbacks.FafBaseDomainsE2Remove) == "function")
            assert(type(Callbacks.FafBaseDomainsE3Staff) == "function")
        """)

    def test_staff_validator_is_injected_when_global_is_unavailable(self):
        lua = self.runtime()
        lua.execute(r"""
            -- FAF strict globals: the prototype cannot see SecureUnits, which
            -- lives in the SimCallbacks module environment (game_28251274).
            SecureUnits = nil

            local rectangle = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            }
            Create({ Active = true, Polygon = rectangle })
            engineer = { Army = 1, Kind = "engineer" }

            local function latestStaffCount(domainId)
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

            -- Without any validator the request is ignored with a warning
            -- instead of raising on the missing global.
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(latestStaffCount(1) == 0)
            local warned = false
            for _, message in pairs(logs) do
                if string.find(message, "SecureUnits", 1, true) then
                    warned = true
                end
            end
            assert(warned, "expected a warning about the missing validator")

            -- The validator injected by the SimCallbacks hook makes staffing
            -- work without any global being visible to the prototype.
            local injected = function(selection)
                local secure = {}
                for _, unit in pairs(selection or {}) do
                    if IsEntity(unit) and OkayToMessWithArmy(unit.Army) then
                        table.insert(secure, unit)
                    end
                end
                return secure
            end
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer }, injected)
            assert(latestStaffCount(1) == 1)
        """)

    def test_staff_moves_units_inside_domain_to_the_click_point(self):
        lua = self.runtime()
        lua.execute(SAFE_MOVE_MOCKS)
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })

            -- Standing inside the polygon is not "already there": the unit
            -- must still walk to the explicit click point (game_28251332
            -- assigned 38 units but moved nobody).
            insideEngineer = makeMoveTestEngineer({ 25, 0, 25 })
            AssignSelected({ Position = { 15, 0, 15 } }, { insideEngineer })
            assert(moveCalls == 1)
            assert(lastMovePosition[1] == 15 and lastMovePosition[3] == 15)
            assert(table.getn(insideEngineer.Queue) == 1)

            -- A unit already standing at the click point gets no redundant order.
            atPointEngineer = makeMoveTestEngineer({ 15.4, 0, 15 })
            AssignSelected({ Position = { 15, 0, 15 } }, { atPointEngineer })
            assert(moveCalls == 1)
            assert(table.getn(atPointEngineer.Queue) == 0)
        """)

    def test_removing_domain_releases_its_roster_without_issuing_orders(self):
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = { Army = 1, Kind = "engineer" }
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            assert(table.getn(threads) == 1)

            RemoveAtPosition({ Position = { 15, 0, 15 } })
            local events = Sync.FafBaseDomainsE2
            assert(events[table.getn(events)].Action == "remove")

            -- A fresh domain can take the same selected engineer after deletion.
            Create({ Active = true, Polygon = {
                { 40, 0, 40 }, { 60, 0, 40 }, { 60, 0, 60 }, { 40, 0, 60 },
            } })
            AssignSelected({ Position = { 45, 0, 45 } }, { engineer })
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Id == 2 and latest.Count == 1)
        """)

    def test_dead_member_is_pruned_and_synced(self):
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = { Army = 1, Kind = "engineer" }
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            engineer.Dead = true

            -- A roster tick prunes the dead member and syncs the new count.
            RosterTick()
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Id == 1 and latest.Count == 0)
        """)

    def test_captured_member_is_released_from_previous_owner_roster(self):
        lua = self.runtime()
        lua.execute(r"""
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            engineer = { Army = 1, Kind = "engineer" }
            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            engineer.Army = 2

            -- A live ownership transfer also invalidates the old reservation.
            RosterTick()
            local latest = Sync.FafBaseDomainsE2[table.getn(Sync.FafBaseDomainsE2)]
            assert(latest.Action == "staff" and latest.Id == 1 and latest.Count == 0)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
