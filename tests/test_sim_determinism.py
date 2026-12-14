"""v55: can any of this desync a game?

The mod only ever reads Sim state (unit positions, health, command queues,
blueprints) and only ever issues orders from Sim. Nothing it remembers is shared
with the UI except the read-only snapshots, and nothing depends on wall-clock time
or randomness. Two guards keep it that way:

1. a static one - the Sim module must not touch sync state, clocks or randomness,
   and every engine order it issues goes through pcall (a refused order is a
   non-event, never a half-issued command);
2. a runtime one - the same simulated world produces a byte-identical job snapshot
   twice, so the bookkeeping is a pure function of engine state.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE, RECT


ROOT = Path(__file__).resolve().parents[1]
SIM_MODULE = ROOT / "lua/sim/domain_visual_prototype.lua"


def code_lines(source):
    """Source without comment tail - what the Lua runtime actually sees."""
    for line in source.splitlines():
        yield line.split("--")[0]


class SimDeterminismTests(unittest.TestCase):
    def test_the_sim_side_only_writes_its_own_sync_namespace(self):
        """Sim -> UI publishing is the mod's own channel (v33), nothing else."""
        offenders = []
        for number, line in enumerate(code_lines(SIM_MODULE.read_text()), start=1):
            text = line.strip()
            if "Sync." in text or "GetSync" in text or "SetSync" in text:
                if "Sync.FafBaseDomains" not in text:
                    offenders.append("%d: %s" % (number, text))
        self.assertEqual(offenders, [],
                         "Sim code must not read or write anybody else's sync data:\n"
                         + "\n".join(offenders))

    def test_nothing_depends_on_clocks_or_randomness(self):
        forbidden = ("math.random", "os.time", "os.clock", "os.date",
                     "GetSystemTime", "RandomFloat")
        offenders = []
        for number, line in enumerate(code_lines(SIM_MODULE.read_text()), start=1):
            for token in forbidden:
                if token in line:
                    offenders.append("%d: %s" % (number, line.strip()))
        self.assertEqual(offenders, [],
                         "a decision must depend on engine state only:\n"
                         + "\n".join(offenders))

    ORDER_CALLS = ("IssueUpgrade(", "IssueBuildMobile(", "IssueBuildFactory(",
                   "IssueRepair(", "IssueGuard(", "IssueMove(", "IssuePatrol(",
                   "IssueAttack(", "IssueFactoryRallyPoint(", "IssueClearCommands(",
                   "IssueStop(", "IssueReclaim(")

    def test_every_engine_order_is_issued_inside_a_pcall_block(self):
        """A refused order must be a non-event, not a half-issued command.

        The check walks back from each order call to the nearest `pcall(` of its
        block: the module issues its orders inside `pcall(function() ... end)`.
        """
        lines = list(code_lines(SIM_MODULE.read_text()))
        offenders = []
        for index, line in enumerate(lines):
            text = line.strip()
            if any(name in text for name in self.ORDER_CALLS):
                guarded = False
                for back in range(index, max(index - 30, -1), -1):
                    if "pcall(" in lines[back]:
                        guarded = True
                        break
                    if lines[back].strip() == "end":
                        break
                if not guarded:
                    offenders.append("%d: %s" % (index + 1, text))
        self.assertEqual(offenders, [],
                         "orders must be issued through pcall:\n" + "\n".join(offenders))

    def test_the_same_world_produces_the_same_snapshot_twice(self):
        """The bookkeeping is a pure function of engine state."""
        def run():
            lua = LuaRuntime(unpack_returned_tuples=True)
            lua.execute(MOCKS)
            lua.execute(JOB_MOCKS)
            lua.execute(SIM_SOURCE)
            return lua.execute(RECT + r"""
                local top = makeStructure({ 15, 0, 15 }, { Bp = "ueb1101" })
                local mex = makeStructure({ 25, 0, 25 }, { Bp = "ueb1103" })
                local radar = makeStructure({ 5, 0, 25 }, { Bp = "ueb3101", Hp = 40 })
                ArmyBrains[1].Structures = { top, mex, radar }
                ArmyBrains[1].Engineers = {
                    makeJobEngineer({ 12, 0, 12 }),
                    makeJobEngineer({ 18, 0, 18 }),
                }
                RosterTick()
                RosterTick()

                top.Dead = true
                radar.Hp = 10
                RosterTick()
                for _ = 1, 5 do
                    RosterTick()
                end

                -- A stable, order-independent rendering of the whole plan.
                local snapshot = GetJobsSnapshot()
                local lines = {}
                for id, domain in pairs(snapshot.Domains) do
                    for key, job in pairs(domain.Jobs or {}) do
                        table.insert(lines, tostring(id) .. "/" .. tostring(key)
                            .. "/" .. tostring(job.Kind)
                            .. "/" .. tostring(job.BlueprintId)
                            .. "/" .. tostring(job.WorkerCount)
                            .. "/" .. tostring(job.Pos[1]) .. "," .. tostring(job.Pos[3]))
                    end
                end
                table.sort(lines)
                return table.concat(lines, "|")
            """)

        first = run()
        second = run()
        self.assertTrue(first, "the world must produce at least one job")
        self.assertEqual(first, second,
                         "the plan must not depend on anything but engine state")


if __name__ == "__main__":
    unittest.main()
