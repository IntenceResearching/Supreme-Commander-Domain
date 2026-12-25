"""v62: the right tier at once, and a factory comes back as the variant it was.

Field report (game_28312040.log): a lost T3 support factory (zab9602) was rebuilt
as T1 by a T3 engineer, then the auto-upgrade turned it into the HQ (uab0202 ->
uab0302). The blueprint chains and categories below copy FAF's, including the T1
factories naming themselves as `UpgradesFromBase`.
"""
import unittest

import test_tier_cascade as cascade

BLUEPRINTS = r"""
    local function bp(from, base, to, categories)
        return { General = { UpgradesFrom = from, UpgradesFromBase = base, UpgradesTo = to },
                 Categories = categories }
    end
    local T1 = { "FACTORY", "BUILTBYTIER1ENGINEER", "BUILTBYTIER3ENGINEER" }
    local HQ = { "FACTORY", "BUILTBYTIER1FACTORY" }
    local SUPPORT = { "FACTORY", "SUPPORTFACTORY", "BUILTBYTIER1FACTORY", "BUILTBYTIER3ENGINEER" }
    __blueprints = {
        uab0102 = bp(nil, "uab0102", "uab0202", T1),
        uab0202 = bp("uab0102", "uab0102", "uab0302", HQ),
        uab0302 = bp("uab0202", "uab0102", nil, { "FACTORY", "BUILTBYTIER2FACTORY" }),
        zab9502 = bp("uab0102", "uab0102", "zab9602", SUPPORT),
        zab9602 = bp("zab9502", "uab0102", nil,
            { "FACTORY", "SUPPORTFACTORY", "BUILTBYTIER2SUPPORTFACTORY", "BUILTBYTIER3ENGINEER" }),
    }

    Lose = function(blueprintId, buildables)
        local factory = makeStructure({ 15, 0, 15 }, { Bp = blueprintId })
        local engineer = makeJobEngineer({ 12, 0, 12 })
        engineer.Buildables = buildables
        ArmyBrains[1].Structures = { factory }
        ArmyBrains[1].Engineers = { engineer }
        RosterTick()
        factory.Dead = true
        ArmyBrains[1].Structures = {}
        RosterTick()
        RosterTick()
        return engineer
    end

    -- The interim building stands finished; `menu` is what it may become.
    Stand = function(blueprintId, engineer, menu)
        local unit = makeStructure({ 15, 0, 15 }, { Bp = blueprintId, Built = false })
        unit.CanBuild = function(self, wanted) return menu[wanted] == true end
        ArmyBrains[1].Structures = { unit }
        engineer.Idle = true
        engineer.Queue = {}
        return unit
    end

    Run = function(passes)
        for _ = 1, passes do
            RosterTick()
        end
    end

    Ordered = function()
        local names = {}
        for _, call in ipairs(upgradeCalls) do
            table.insert(names, call.BlueprintId)
        end
        return table.concat(names, ",")
    end
"""


class FactoryVariantTests(unittest.TestCase):
    def runtime(self):
        lua = cascade.TierCascadeTests().runtime()
        lua.execute(cascade.HELPERS + cascade.RECT + BLUEPRINTS)
        return lua

    def test_a_t3_support_factory_is_placed_directly(self):
        lua = self.runtime()
        lua.execute(r"""
            Lose("zab9602", { uab0102 = true, zab9502 = true, zab9602 = true })
            assert(buildCalls[1].BlueprintId == "zab9602", tostring(buildCalls[1].BlueprintId))
        """)

    def test_the_highest_placeable_support_tier_is_chosen(self):
        lua = self.runtime()
        lua.execute(r"""
            Lose("zab9602", { uab0102 = true, zab9502 = true })
            assert(buildCalls[1].BlueprintId == "zab9502", tostring(buildCalls[1].BlueprintId))
        """)

    def test_a_lost_t1_factory_is_rebuilt(self):
        lua = self.runtime()
        lua.execute(r"""
            Lose("uab0102", { uab0102 = true })
            assert(buildCalls[1] and buildCalls[1].BlueprintId == "uab0102")
        """)

    def test_an_hq_is_never_placed_from_scratch(self):
        lua = self.runtime()
        lua.execute(r"""
            Lose("uab0302", { uab0102 = true, uab0302 = true })
            assert(buildCalls[1].BlueprintId == "uab0102", tostring(buildCalls[1].BlueprintId))
        """)

    def test_a_support_factory_never_climbs_into_the_hq(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("zab9602", { uab0102 = true })
            -- No HQ yet: the support rung is restricted, the HQ one is not.
            Stand("uab0102", engineer, { uab0202 = true })
            Run(60)
            assert(Ordered() == "", "ordered without an HQ: " .. Ordered())
            assert(JobCount(1) == 1)
            -- The HQ is back.
            Stand("uab0102", engineer, { uab0202 = true, zab9502 = true })
            Run(20)
            assert(upgradeCalls[1] and upgradeCalls[1].BlueprintId == "zab9502", Ordered())
            for _, call in ipairs(upgradeCalls) do
                assert(call.BlueprintId ~= "uab0202", Ordered())
            end
        """)

    def test_a_running_upgrade_is_not_mistaken_for_a_refusal(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("uab0302", { uab0102 = true })
            local unit = Stand("uab0102", engineer, { uab0202 = true })
            Run(3)
            assert(Ordered() == "uab0202", Ordered())
            -- The old unit is not "being built" while it upgrades itself.
            unit.UnitBeingBuilt = { Dead = false }
            Run(40)
            assert(Ordered() == "uab0202", Ordered())
        """)

    def test_the_other_variant_on_the_cell_closes_the_request(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("zab9602", { uab0102 = true })
            Stand("uab0102", engineer, {})
            Run(3)
            Stand("uab0202", engineer, { uab0302 = true, uab0102 = true })
            Run(20)
            assert(Ordered() == "", Ordered())
            assert(JobCount(1) == 0, "jobs: " .. tostring(JobCount(1)))
        """)

    def test_an_interim_building_lost_while_climbing_is_rebuilt_and_upgraded(self):
        lua = self.runtime()
        lua.execute(r"""
            local engineer = Lose("uab0302", { uab0102 = true })
            Stand("uab0102", engineer, { uab0202 = true })
            Run(3)
            assert(Ordered() == "uab0202", Ordered())
            ArmyBrains[1].Structures[1].Dead = true      -- the enemy kills the T1
            ArmyBrains[1].Structures = {}
            Run(3)
            Stand("uab0102", engineer, { uab0202 = true })
            Run(3)
            assert(Ordered() == "uab0202,uab0202", Ordered())
        """)


if __name__ == "__main__":
    unittest.main()
