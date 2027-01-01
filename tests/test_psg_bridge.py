"""v63: the Platoon Squad Generator contract (PSGFactoryBridge) and the upgrade
the player cancels. PSG itself is a mock: whether two sim mods share `_G` can
only be seen in game.
"""
import unittest

import test_factory_variants as variants

PSG = r"""
    events = {}
    psgInGroup, psgQueue = true, true
    rawset(_G, "PSGFactoryBridge", {
        version = 1,
        Owns = function(army, x, z) return psgInGroup, psgQueue end,
        Notify = function(event, army, x, z, unit)
            assert(army == 1 and x == 15 and z == 15)
            assert((unit ~= nil) == (event == "restored"), "unit goes with restored only")
            table.insert(events, event)
        end,
    })
    Events = function() return table.concat(events, ",") end
"""

# The mock keeps a building "under construction" after every order; FAF does not.
REAL = r"""
    function real(unit, id)
        unit.Blueprint = __blueprints[id]
        unit.Blueprint.BlueprintId = id
        return unit
    end
    function pass(unit, engineer, count)
        for _ = 1, count do
            unit.Built = false
            engineer.Idle = true
            engineer.Queue = {}
            RosterTick()
        end
    end

    -- A T1 factory with a queue, a rally point and a guard order is lost and
    -- rebuilt at the same tier.
    queued, guards, rallies = 0, 0, 0
    IssueBuildFactory = function() queued = queued + 1 end
    IssueGuard = function(units) if units[1].Restored then guards = guards + 1 end end
    IssueFactoryRallyPoint = function() rallies = rallies + 1 end
    restoredBlueprint = nil
    factorySerial = 0
    local function factory()
        factorySerial = factorySerial + 1
        local unit = real(makeStructure({ 15, 0, 15 }, { Bp = "uab0102" }), "uab0102")
        unit.Queue = {}
        function unit:GetCommandQueue() return self.Queue end
        function unit:GetRallyPoint() return { 20, 0, 20 } end
        if restoredBlueprint ~= nil and factorySerial > 1 then
            function unit:GetBlueprint() return restoredBlueprint end
        end
        return unit
    end
    Cycle = function()
        local old = factory()
        local other = makeStructure({ 25, 0, 25 }, {})
        old.Queue = {
            { type = "Guard", target = other },
            { commandType = 7, blueprintId = "uel0201" },
        }
        local engineer = makeJobEngineer({ 12, 0, 12 })
        engineer.Buildables = { uab0102 = true }
        ArmyBrains[1].Structures = { old, other }
        ArmyBrains[1].Engineers = { engineer }
        RosterTick()
        old.Dead = true
        ArmyBrains[1].Structures = { other }
        RosterTick()
        RosterTick()
        local new = factory()
        new.Restored = true
        ArmyBrains[1].Structures = { new, other }
        for _ = 1, 4 do RosterTick() end
    end
"""


class Base(unittest.TestCase):
    def runtime(self, psg=True):
        lua = variants.FactoryVariantTests().runtime()
        if psg:
            lua.execute(PSG)
        lua.execute(REAL)
        return lua


class BridgeTests(Base):
    def test_queue_and_guard_are_left_to_psg(self):
        lua = self.runtime()
        lua.execute(r"""
            Cycle()
            assert(Events() == "rebuild,restored", Events())
            assert(queued == 0, "queued " .. queued)
            assert(guards == 0, "guards " .. guards)
            assert(rallies == 1, "rallies " .. rallies)
        """)

    def test_a_group_without_production_gets_its_queue_back(self):
        lua = self.runtime()
        lua.execute("psgQueue = false Cycle() assert(queued == 1 and guards == 0, queued .. ' ' .. guards)")

    def test_a_factory_outside_psg_is_restored_as_before(self):
        lua = self.runtime()
        lua.execute("psgInGroup, psgQueue = false, false Cycle() assert(queued == 1 and guards == 1)")

    def test_without_psg_nothing_changes(self):
        lua = self.runtime(psg=False)
        lua.execute("Cycle() assert(queued == 1 and guards == 1 and rallies == 1)")

    def test_a_broken_or_foreign_bridge_counts_as_no_psg(self):
        for bridge in (
            '{ version = 1, Owns = function() error("boom") end, Notify = function() error("boom") end }',
            '{ version = 2, Owns = function() return true, true end, Notify = function() end }',
        ):
            lua = self.runtime(psg=False)
            lua.execute('rawset(_G, "PSGFactoryBridge", ' + bridge + ") Cycle() assert(queued == 1 and guards == 1)")

    def lost(self, script):
        lua = self.runtime()
        lua.execute(r"""
            engineer = Lose("uab0102", { uab0102 = true })
            assert(Events() == "rebuild", Events())
        """)
        lua.execute(script)

    def test_a_cold_domain_releases_the_request(self):
        self.lost(r"""
            ToggleDomainActivityAt({ Position = { 15, 0, 15 } })
            RosterTick()
            assert(Events() == "rebuild,released", Events())
        """)

    def test_removing_the_domain_releases_the_request(self):
        self.lost(r"""
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            assert(Events() == "rebuild,released", Events())
        """)

    def test_the_other_factory_variant_releases_the_request(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("zab9602", { uab0102 = true })
            Stand("uab0102", engineer, {})
            Run(3)
            Stand("uab0202", engineer, {})
            Run(10)
            assert(Events() == "rebuild,released", Events())
        """)

    def test_demolishing_the_interim_building_cancels_the_request_once(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("uab0302", { uab0102 = true })
            local unit = real(Stand("uab0102", engineer, {}), "uab0102")
            pass(unit, engineer, 3)
            MarkOwnerSelfDestruct({ unit }, true)
            unit.Dead = true
            ArmyBrains[1].Structures = {}
            Run(3)
            assert(Events() == "rebuild,cancelled", Events())
        """)

    def test_demolishing_a_factory_without_a_request_is_reported(self):
        lua = self.runtime()
        lua.execute(r"""
            local unit = makeStructure({ 15, 0, 15 }, { Bp = "uab0102" })
            unit.Blueprint = __blueprints.uab0102
            unit.Blueprint.BlueprintId = "uab0102"
            function unit:IsFactory() return true end
            local plain = EntityCategoryContains
            ArmyBrains[1].Structures = { unit }
            RosterTick()
            MarkOwnerSelfDestruct({ unit }, true)
            unit.Dead = true
            ArmyBrains[1].Structures = {}
            Run(3)
            assert(Events() == "cancelled", Events())
        """)


class CancelledUpgradeTests(Base):
    SETUP = r"""
        engineer = Lose("uab0302", { uab0102 = true })
        unit = real(Stand("uab0202", engineer, { uab0302 = true }), "uab0202")
        pass(unit, engineer, 3)
        unit.UnitBeingBuilt = { Dead = false, UnitId = "uab0302" }   -- the upgrade runs
        pass(unit, engineer, 10)
        assert(Ordered() == "uab0302", Ordered())
    """

    def run_after_setup(self, script):
        lua = self.runtime()
        lua.execute("do " + self.SETUP.replace("engineer = ", "engineer = ", 1) + " end")
        lua.execute(script)

    def test_an_upgrade_the_player_cancelled_is_given_up(self):
        self.run_after_setup(r"""
            unit.UnitBeingBuilt = nil
            for _ = 1, 60 do unit.Built = false engineer.Idle = true engineer.Queue = {} RosterTick() end
            assert(Ordered() == "uab0302", "ordered again: " .. Ordered())
            assert(JobCount(1) == 0, "the request is still open")
            assert(Events() == "rebuild,cancelled", Events())
        """)

    def test_units_ordered_right_after_the_cancel_do_not_hide_it(self):
        self.run_after_setup(r"""
            unit.UnitBeingBuilt = { Dead = false, UnitId = "uel0201" }
            for _ = 1, 4 do unit.Built = false RosterTick() end
            assert(JobCount(1) == 0 and Events() == "rebuild,cancelled", Events())
        """)

    # A pass as the game runs it: ten slices, half a second each. The order goes
    # out in slice 0; what the engine and the player do next is told per slice.
    SLICED = r"""
        engineer = Lose("uab0302", { uab0102 = true })
        unit = real(Stand("uab0202", engineer, { uab0302 = true }), "uab0202")
        function Sliced(passes, after)
            for _ = 1, passes do
                unit.Built = false
                engineer.Idle = true
                engineer.Queue = {}
                for slice = 0, 9 do
                    RosterTickSlice(slice)
                    if after then after(slice) end
                end
            end
        end
    """

    def test_an_upgrade_stopped_within_one_pass_is_a_cancel(self):
        lua = self.runtime()
        lua.execute(self.SLICED + r"""
            local ordered = 0
            Sliced(25, function()
                if Ordered() == "" then return end
                ordered = ordered + 1
                if ordered == 1 then unit.UnitBeingBuilt = { Dead = false, UnitId = "uab0302" } end
                if ordered == 3 then unit.UnitBeingBuilt = nil end      -- the player stops it after a second
            end)
            assert(Ordered() == "uab0302", "ordered again: " .. Ordered())
            assert(JobCount(1) == 0, "the request is still open")
            assert(Events() == "rebuild,cancelled", Events())
        """)

    def test_an_upgrade_that_never_started_is_not_a_cancel(self):
        lua = self.runtime()
        lua.execute(self.SLICED + r"""
            Sliced(25)
            assert(Ordered() == "uab0302", Ordered())
            assert(JobCount(1) == 1 and Events() == "rebuild", Events())
        """)

    def test_a_paused_or_finished_upgrade_is_not_a_cancel(self):
        self.run_after_setup(r"""
            -- paused: the construction is still there
            for _ = 1, 30 do unit.Built = false RosterTick() end
            assert(JobCount(1) == 1 and Events() == "rebuild", Events())
            local done = makeStructure({ 15, 0, 15 }, { Bp = "uab0302", Built = false })
            unit.Dead = true
            ArmyBrains[1].Structures = { done }
            for _ = 1, 6 do RosterTick() end
            assert(Events() == "rebuild,restored", Events())
        """)

    def test_a_guard_order_does_not_hold_the_upgrade_for_ever(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("uab0302", { uab0102 = true })
            local unit = real(Stand("uab0102", engineer, { uab0202 = true }), "uab0102")
            unit.Queue = { { commandType = 15 } }       -- Guard: an order, not production
            function unit:GetCommandQueue() return self.Queue end
            pass(unit, engineer, 60)
            assert(Ordered() ~= "", "the upgrade was never ordered")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
