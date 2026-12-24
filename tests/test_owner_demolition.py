"""v63: what the owner destroys on purpose - both kinds of self-destruct and reclaim.

FAF declares `local Callbacks` in /lua/SimCallbacks.lua and the hook file is
appended to it, so the hook is loaded here the same way: one chunk with a local.
"""
from pathlib import Path
import unittest

import test_demolition_and_queue as demolition

HOOK = (Path(__file__).resolve().parents[1] / "hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")

# FAF's lua/selfdestruct.lua in miniature.
FAF = r"""
local Callbacks = {}
Callbacks.ToggleSelfDestruct = function(data, units)
    local togglingOff = false
    for _, unit in pairs(units) do
        if data.noDelay then
            unit.Dead = true
        elseif unit.SelfDestructThread then
            unit.SelfDestructThread = false
            togglingOff = true
        end
    end
    if not data.noDelay and not togglingOff then
        for _, unit in pairs(units) do
            unit.SelfDestructThread = true
        end
    end
end
Toggle = function(data, units) return Callbacks.ToggleSelfDestruct(data, units) end
"""


class OwnerDemolitionTests(unittest.TestCase):
    def runtime(self):
        lua = demolition.DemolitionAndQueueTests().runtime()
        lua.execute(r"""
            __active_mods = { { uid = "supreme_commander_domain_63", location = "/mock" } }
            prototype = { MarkOwnerSelfDestruct = MarkOwnerSelfDestruct }
            import = function() return prototype end
        """)
        lua.execute(FAF + HOOK)
        lua.execute(demolition.HELPERS + demolition.RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { makeJobEngineer({ 12, 0, 12 }) }
            RosterTick()

            Lose = function()
                tower.Dead = true
                ArmyBrains[1].Structures = {}
                RosterTick()
            end
        """)
        return lua

    def rebuilt(self, script):
        lua = self.runtime()
        lua.execute(script)
        return lua.execute("return jobMetrics().RebuildCreated")

    def test_an_instant_self_destruct_is_not_rebuilt(self):
        self.assertEqual(self.rebuilt("Toggle({ owner = 1, noDelay = true }, { tower }) Lose()"), 0)

    def test_a_countdown_self_destruct_is_not_rebuilt(self):
        self.assertEqual(self.rebuilt("Toggle({ owner = 1 }, { tower }) Lose()"), 0)

    def test_an_instant_kill_during_a_countdown_is_not_a_cancel(self):
        self.assertEqual(self.rebuilt(
            "Toggle({ owner = 1 }, { tower }) Toggle({ owner = 1, noDelay = true }, { tower }) Lose()"), 0)

    def test_a_cancelled_countdown_leaves_no_veto(self):
        self.assertEqual(self.rebuilt(
            "Toggle({ owner = 1 }, { tower }) Toggle({ owner = 1 }, { tower }) RosterTick() Lose()"), 1)

    def test_a_mark_on_a_surviving_unit_expires_with_its_cell(self):
        # FAF may ignore part of the selection (FullShare with an ACU in it).
        self.assertEqual(self.rebuilt("prototype.MarkOwnerSelfDestruct({ tower }, true) RosterTick() Lose()"), 1)

    def test_a_press_that_cancels_a_countdown_marks_nothing_else(self):
        # FAF: one running countdown in the selection turns the press into a cancel.
        self.assertEqual(self.rebuilt(
            "local other = makeStructure({ 21, 0, 21 }, {}) other.SelfDestructThread = {} "
            "Toggle({ owner = 1 }, { other, tower }) Lose()"), 1)

    def test_a_building_under_reclaim_is_not_repaired(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = ArmyBrains[1].Engineers[1]
            tower.Hp = 0.5
            tower.Health = 0.5
            tower.GetHealthPercent = function() return 0.5 end
            tower.GetHealth = function(self) return 0.5 * self:GetMaxHealth() end
            RosterTick()
            assert(JobCount() == 1, "control: a damaged building gets a repair job")

            local plain = engineer.IsUnitState
            engineer.EntityBeingReclaimed = tower
            engineer.IsUnitState = function(self, state) return state == "Reclaiming" end
            tower.Army = 1
            RosterTick()
            assert(JobCount() == 0, "the repair still fights the reclaim: " .. JobCount())
            RosterTick()
            assert(JobCount() == 0)

            -- The player stops reclaiming: the damage is repaired again.
            engineer.EntityBeingReclaimed = nil
            engineer.IsUnitState = plain
            for _ = 1, 6 do RosterTick() end
            assert(JobCount() == 1, "repair never came back")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
