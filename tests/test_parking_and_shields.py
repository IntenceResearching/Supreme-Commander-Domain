"""v38: idle engineers park under shields and top the domes up in their free time.

Two complaints from the field drove this:

* after a repair the worker stayed next to the building it had just fixed - in
  the line of fire and bunched together with the rest of the staff instead of
  waiting somewhere safe, and fifteen engineers all crowded onto one shield;
* nothing used the idle time: a dome that had been knocked down to half strength
  was left to regenerate on its own while the engineers stood around.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime test.
"""
from lupa.lua51 import LuaRuntime
import unittest

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE


BIG_RECT = """
Create({ Active = true, Polygon = {
    { 10, 0, 10 }, { 50, 0, 10 }, { 50, 0, 50 }, { 10, 0, 50 },
} })
"""


class ParkingAndShieldTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_an_idle_member_parks_at_the_shield_not_on_the_repaired_building(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 45, 0, 45 }, { Shield = true, ShieldRatio = 1 })
            local damaged = makeStructure({ 42, 0, 42 }, { Hp = 40 })
            local engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Structures = { shield, damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            assert(table.getn(repairCalls) == 1, "the damage is repaired first")

            -- Repair finished: the worker walks to the shield ring, never to the
            -- building it just fixed and never to the bare centre.
            damaged.Health = 100
            RosterTick()

            assert(lastMovePosition ~= false, "the freed worker walks somewhere")
            local dx = lastMovePosition[1] - 45
            local dz = lastMovePosition[3] - 45
            assert(math.sqrt(dx * dx + dz * dz) <= 13, "parked on the shield ring")
            assert(math.abs(lastMovePosition[1] - 30) > 1 or math.abs(lastMovePosition[3] - 30) > 1,
                "not parked in the bare centre")

            local parking = GetParkingSnapshot().Domains["1"]
            assert(parking.Shields == 1)
            assert(table.getn(parking.Members) == 1)
            local spot = parking.Members[1].Spot
            assert(math.sqrt((spot[1] - 45) * (spot[1] - 45) + (spot[3] - 45) * (spot[3] - 45)) <= 13)
        """)

    def test_an_engineer_walking_to_its_spot_is_still_available(self):
        """v46: the walk home is our order, so it must not cost availability.

        Field report: "engineers walking to the idle spot at a shield or the
        domain centre are not picked up". They were not: the free-unit check
        refused them with "unit is not idle" and "unit has existing queued
        orders" for as long as the walk lasted, which is exactly when a fresh
        job needs a man.
        """
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 45, 0, 45 }, { Shield = true, ShieldRatio = 1 })
            local tower = makeStructure({ 20, 0, 20 }, {})
            local engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Structures = { shield, tower }
            ArmyBrains[1].Engineers = { engineer }

            -- Two job-free passes park the engineer: our own move is in its queue
            -- and the engine no longer calls it idle.
            RosterTick()
            RosterTick()
            assert(table.getn(engineer.Queue) == 1, "the parking move is on its way")
            assert(engineer.Idle == false, "a walking engineer is not idle")
            local parkingMove = engineer.Queue[1]._c_object

            -- A structure breaks while it walks: the engineer is hired anyway.
            tower.Dead = true
            ArmyBrains[1].Structures = { shield }
            RosterTick()

            assert(jobMetrics().ParkingPickups == 1, "the walker was taken")
            assert(table.getn(buildCalls) == 1, "and it got the rebuild order")
            assert(table.getn(engineer.Queue) == 1, "one order, the job")
            assert(engineer.Queue[1]._c_object ~= parkingMove,
                "the parking move was replaced, not queued behind")
        """)

    def test_a_foreign_order_keeps_a_walking_engineer_unavailable(self):
        """Only our own move is forgiven: a player order still blocks the pool."""
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local tower = makeStructure({ 20, 0, 20 }, {})
            local engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }

            -- A move the mod did not issue.
            IssueMove({ engineer }, { 40, 0, 40 })
            assert(engineer.Idle == false)

            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(table.getn(buildCalls) == 0, "a moving engineer under a player order is not hired")
        """)

    def test_a_non_numeric_entity_id_does_not_break_the_shield_ring(self):
        """E-7/E-34: EntityId is a string. The ring offset used to call
        math.mod on it directly, so an id that is not a decimal number raised
        inside the roster tick and the worker never parked."""
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 45, 0, 45 }, { Shield = true, ShieldRatio = 1 })
            shield.EntityId = "entity-a7f"
            local damaged = makeStructure({ 42, 0, 42 }, { Hp = 40 })
            local engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Structures = { shield, damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            damaged.Health = 100
            RosterTick()

            assert(lastMovePosition ~= false, "the worker still walks to the shield ring")
            local parking = GetParkingSnapshot().Domains["1"]
            assert(parking.Shields == 1)
            assert(table.getn(parking.Members) == 1, "the worker is parked")
        """)

    def test_members_are_spread_over_all_shields(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- Three shields and six staffed engineers: two per shield, never all
            -- six on the closest one.
            local s1 = makeStructure({ 14, 0, 14 }, { Shield = true, ShieldRatio = 1 })
            local s2 = makeStructure({ 46, 0, 14 }, { Shield = true, ShieldRatio = 1 })
            local s3 = makeStructure({ 14, 0, 46 }, { Shield = true, ShieldRatio = 1 })
            ArmyBrains[1].Structures = { s1, s2, s3 }

            local engineers = {}
            for index = 1, 6 do
                table.insert(engineers, makeJobEngineer({ 30 + index, 0, 30 }))
            end
            ArmyBrains[1].Engineers = engineers

            local function validator(selection)
                return selection
            end
            for _, engineer in pairs(engineers) do
                AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { engineer }, validator)
            end

            RosterTick()

            local parking = GetParkingSnapshot().Domains["1"]
            assert(parking.Shields == 3)
            assert(table.getn(parking.Members) == 6)

            local function nearestShield(spot)
                local best, bestDist = false, 1e9
                for index, shield in pairs({ s1, s2, s3 }) do
                    local pos = shield:GetPosition()
                    local dx = spot[1] - pos[1]
                    local dz = spot[3] - pos[3]
                    local dist = math.sqrt(dx * dx + dz * dz)
                    if dist < bestDist then
                        best, bestDist = index, dist
                    end
                end
                return best, bestDist
            end

            local perShield = { 0, 0, 0 }
            for _, member in pairs(parking.Members) do
                local which, dist = nearestShield(member.Spot)
                assert(dist <= 13, "every spot sits on a shield ring")
                perShield[which] = perShield[which] + 1
            end
            assert(perShield[1] == 2 and perShield[2] == 2 and perShield[3] == 2,
                "six engineers spread two per shield")
        """)

    def test_a_dome_below_ninety_percent_gets_idle_engineers(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 30, 0, 30 }, { Shield = true, ShieldRatio = 0.5 })
            local engineer = makeJobEngineer({ 28, 0, 28 })
            ArmyBrains[1].Structures = { shield }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()

            assert(jobMetrics().ShieldRecharges == 1, "a dome at half strength is topped up")
            assert(table.getn(repairCalls) == 1)
            assert(repairCalls[1].Target == shield, "the repair order goes to the generator")

            local jobs = GetJobsSnapshot().Domains["1"].Jobs
            assert(table.getn(jobs) == 1)
            assert(jobs[1].Shield == true, "the job is flagged as shield work")
            assert(jobs[1].Kind == "repair")

            -- The dome comes back up: the job closes by itself.
            shield.ShieldRatio = 1
            RosterTick()

            assert(jobMetrics().ShieldRecharged == 1)
            assert(table.getn(GetJobsSnapshot().Domains["1"].Jobs) == 0, "no job left behind")
            local dx = lastMovePosition[1] - 30
            local dz = lastMovePosition[3] - 30
            assert(math.sqrt(dx * dx + dz * dz) < 20, "the freed engineer parks on its shield ring")
        """)

    def test_shield_recharge_takes_only_engineers_that_real_work_does_not_need(self):
        """v64: the dome job exists even mid-repair, but real damage always
        wins the worker - shield recharges sort after every real repair.

        The old version waited for total silence before creating the job, and
        a long repair or a pending upgrade could silence the domain for so
        long that a damaged shield was never assisted at all.
        """
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 30, 0, 30 }, { Shield = true, ShieldRatio = 0.5 })
            local damaged = makeStructure({ 34, 0, 34 }, { Hp = 40 })
            -- Parked exactly on the shield: the mock never "arrives" a move, so a
            -- worker that had to walk would stay busy for the rest of the test.
            local engineer = makeJobEngineer({ 30, 0, 30 })
            ArmyBrains[1].Structures = { shield, damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()

            -- The dome gets its job at once, no silence required...
            assert(jobMetrics().ShieldRecharges == 1, "a damaged dome gets a job at once")
            local jobs = GetJobsSnapshot().Domains["1"].Jobs
            assert(table.getn(jobs) == 2, "repair and shield jobs coexist")
            -- ...but the only engineer goes to the real damage.
            assert(repairCalls[1].Target == damaged, "real damage comes first")
            for _, call in pairs(repairCalls) do
                assert(call.Target ~= shield, "the dome waits for a leftover engineer")
            end

            -- Whole again: the repair closes and the freed engineer tops the
            -- dome up - the job was waiting, not recreated.
            damaged.Health = 100
            RosterTick()
            engineer.Queue = {}
            engineer.Idle = true
            RosterTick()

            assert(repairCalls[table.getn(repairCalls)].Target == shield)
            assert(jobMetrics().ShieldRecharges == 1, "the dome job was not recreated")
        """)

    def test_shield_ratio_is_read_from_the_shield_entity(self):
        """v64: FAF keeps the bubble health on MyShield; the engine's
        GetShieldRatio is only a fallback. A build without that getter must
        still assist its domes - that missing getter was one plausible cause of
        the field report "engineers never helped a damaged shield"."""
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local shield = makeStructure({ 30, 0, 30 }, { Shield = true, ShieldRatio = 1 })
            shield.GetShieldRatio = nil              -- the engine getter is gone
            shield.MyShield.GetHealth = function() return 40 end
            shield.MyShield.GetMaxHealth = function() return 100 end
            local engineer = makeJobEngineer({ 28, 0, 28 })
            ArmyBrains[1].Structures = { shield }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()

            assert(jobMetrics().ShieldRecharges == 1,
                "a dome at 40% is topped up from the shield entity's health")
            assert(repairCalls[1].Target == shield, "the repair order goes to the generator")
        """)

    def test_the_parking_ring_sits_half_way_along_the_dome_radius(self):
        """v64: the ring follows the real ShieldSize instead of a fixed 12 m.

        FAF's ShieldSize is the bubble diameter, the parking boundary belongs
        half-way along the radius, i.e. at a quarter of ShieldSize - so the
        staff stands under the dome rather than far from its border."""
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- ShieldSize 60: bubble radius 30, half-radius ring at 15.
            local shield = makeStructure({ 30, 0, 30 },
                { Shield = true, ShieldRatio = 1, ShieldSize = 60 })
            ArmyBrains[1].Structures = { shield }

            local engineers = {}
            for index = 1, 6 do
                table.insert(engineers, makeJobEngineer({ 30 + index, 0, 31 }))
            end
            ArmyBrains[1].Engineers = engineers
            local function validator(selection)
                return selection
            end
            for _, engineer in pairs(engineers) do
                AssignSelectionToDomain({ Position = { 30, 0, 31 } }, { engineer }, validator)
            end

            RosterTick()
            RosterTick()

            local members = GetParkingSnapshot().Domains["1"].Members
            assert(table.getn(members) == 6)
            for _, member in pairs(members) do
                local dx = member.Spot[1] - 30
                local dz = member.Spot[3] - 30
                local dist = math.sqrt(dx * dx + dz * dz)
                assert(math.abs(dist - 15) < 0.01,
                    "on the half-radius ring (15), got " .. tostring(dist))
            end
        """)

    def test_a_switched_off_shield_is_not_recharged(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- The player turned the shield off: repairing it would burn energy
            -- and mass for nothing, so the mod leaves it alone.
            local shield = makeStructure({ 30, 0, 30 },
                { Shield = true, ShieldRatio = 0.4, ShieldOn = false })
            local engineer = makeJobEngineer({ 28, 0, 28 })
            ArmyBrains[1].Structures = { shield }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()

            assert(jobMetrics().ShieldRecharges == nil, "a switched off shield is left alone")
            assert(table.getn(GetJobsSnapshot().Domains["1"].Jobs) == 0)
            assert(table.getn(repairCalls) == 0)
        """)

    def test_a_cold_domain_with_assigned_staff_recharges_its_shield(self):
        """v64 user correction: cold never auto-hires, but explicitly assigned
        engineers work the domain - and that includes topping up a dome.

        CanWorkDomain is `Active OR explicit staff`, so the same gate that
        lets a hand-picked engineer resume repairs and rebuilds in a cold
        domain also lets shield recharge jobs through. Without staff the
        dome is left alone, like every other request."""
        lua = self.runtime()
        lua.execute(r"""
            Create({ Polygon = {
                { 10, 0, 10 }, { 50, 0, 10 }, { 50, 0, 50 }, { 10, 0, 50 },
            } })
            local shield = makeStructure({ 30, 0, 30 }, { Shield = true, ShieldRatio = 0.5 })
            local engineer = makeJobEngineer({ 28, 0, 28 })
            ArmyBrains[1].Structures = { shield }
            ArmyBrains[1].Engineers = { engineer }

            -- Cold and unstaffed: the dome waits with everything else.
            RosterTick()
            assert(jobMetrics().ShieldRecharges == nil,
                "a cold domain without staff leaves its dome alone")

            -- One engineer assigned by hand: the domain works, dome included.
            local function validator(selection)
                return selection
            end
            AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { engineer }, validator)
            RosterTick()

            assert(jobMetrics().ShieldRecharges == 1,
                "assigned staff restores the shield work, dome included")
            assert(repairCalls[1].Target == shield,
                "the repair order goes to the generator")
        """)

    def test_without_shields_the_centre_ring_is_the_parking_lot(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            local engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Engineers = { engineer }

            -- Parking waits for two job-free passes (v39): walking costs
            -- availability, so nobody is sent for a stroll the moment they exist.
            RosterTick()
            RosterTick()

            local parking = GetParkingSnapshot().Domains["1"]
            assert(parking.Shields == 0)
            assert(table.getn(parking.Members) == 1)
            local spot = parking.Members[1].Spot
            local dx = spot[1] - 30
            local dz = spot[3] - 30
            local dist = math.sqrt(dx * dx + dz * dz)
            assert(dist > 1 and dist < 13, "no shield: a slot on the centre ring")
            assert(lastMovePosition[1] == spot[1] and lastMovePosition[3] == spot[3])
        """)


    def test_no_two_members_share_a_parking_coordinate(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- One shield, six staffed engineers: six distinct slots on its rings,
            -- never the same point twice and never a pile on the generator.
            local shield = makeStructure({ 30, 0, 30 }, { Shield = true, ShieldRatio = 1 })
            ArmyBrains[1].Structures = { shield }

            local engineers = {}
            for index = 1, 6 do
                table.insert(engineers, makeJobEngineer({ 28 + index, 0, 28 }))
            end
            ArmyBrains[1].Engineers = engineers

            local function validator(selection)
                return selection
            end
            for _, engineer in pairs(engineers) do
                AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { engineer }, validator)
            end

            RosterTick()

            local members = GetParkingSnapshot().Domains["1"].Members
            assert(table.getn(members) == 6)
            for a = 1, 6 do
                local spot = members[a].Spot
                local distToShield = math.sqrt((spot[1] - 30) * (spot[1] - 30)
                    + (spot[3] - 30) * (spot[3] - 30))
                assert(distToShield > 1, "nobody stands on the generator itself")
                assert(distToShield < 30, "slots stay on the shield rings")
                for b = a + 1, 6 do
                    local other = members[b].Spot
                    local dx = spot[1] - other[1]
                    local dz = spot[3] - other[3]
                    assert(math.sqrt(dx * dx + dz * dz) > 4,
                        "two engineers never share a coordinate")
                end
            end
        """)

    def test_the_centre_parking_lot_is_a_ring_not_one_point(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- No shields at all: the centre itself is a ring of slots, so a big
            -- staff does not end up in one pile on the middle of the zone.
            local engineers = {}
            for index = 1, 6 do
                table.insert(engineers, makeJobEngineer({ 30 + index, 0, 30 }))
            end
            ArmyBrains[1].Engineers = engineers

            local function validator(selection)
                return selection
            end
            for _, engineer in pairs(engineers) do
                AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { engineer }, validator)
            end

            RosterTick()

            local members = GetParkingSnapshot().Domains["1"].Members
            assert(table.getn(members) == 6)
            for a = 1, 6 do
                local spot = members[a].Spot
                local dist = math.sqrt((spot[1] - 30) * (spot[1] - 30)
                    + (spot[3] - 30) * (spot[3] - 30))
                assert(dist > 1, "not the exact centre point")
                assert(dist < 20, "still inside the zone centre area")
                for b = a + 1, 6 do
                    local other = members[b].Spot
                    local dx = spot[1] - other[1]
                    local dz = spot[3] - other[3]
                    assert(math.sqrt(dx * dx + dz * dz) > 4,
                        "the centre ring keeps engineers apart")
                end
            end
        """)

    def test_shoulder_to_shoulder_engineers_step_apart(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- Two engineers were staffed onto the same click point and stand in
            -- one spot. In free time each walks to its own slot.
            local e1 = makeJobEngineer({ 30, 0, 30 })
            local e2 = makeJobEngineer({ 30, 0, 30 })
            ArmyBrains[1].Engineers = { e1, e2 }

            local function validator(selection)
                return selection
            end
            AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { e1 }, validator)
            AssignSelectionToDomain({ Position = { 30, 0, 30 } }, { e2 }, validator)

            -- The staff moves (to the click point) are done, both stand still.
            e1.Queue = {}
            e1.Idle = true
            e2.Queue = {}
            e2.Idle = true
            local movesBefore = moveCalls

            RosterTick()
            RosterTick()

            assert(moveCalls == movesBefore + 2, "both clumped engineers step aside")

            local members = GetParkingSnapshot().Domains["1"].Members
            local s1 = members[1].Spot
            local s2 = members[2].Spot
            local spotGap = math.sqrt((s1[1] - s2[1]) * (s1[1] - s2[1])
                + (s1[3] - s2[3]) * (s1[3] - s2[3]))
            assert(spotGap > 4, "their slots are not the same coordinate")
        """)

    def test_a_lone_member_is_not_nudged(self):
        lua = self.runtime()
        lua.execute(BIG_RECT + r"""
            -- One engineer, already inside the parking area: no walk, because a
            -- pointless stroll would cost it the next job.
            local engineer = makeJobEngineer({ 33, 0, 30 })
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            RosterTick()
            RosterTick()

            assert(moveCalls == 0, "a lone parked engineer is left alone")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
