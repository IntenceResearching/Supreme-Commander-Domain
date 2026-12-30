"""v67 regression tests for the long-game Lua heap exhaustion in
game_238023_28342505.log.

The log ended after 2h13m of session time with
``ACCESS_VIOLATION: Write to 0x0611F000  Out of memory/Alloc error``, the heap
at 1.501G / 1.080G, and the first mod-side failure
``domain 5 scan failed (contained): out of memory`` followed by
``roster slice 9 failed (contained): out of memory``. FA's 32-bit Lua heap has
very little headroom left; the mod must not keep churning closures, leaking
per-unit state or retrying allocations after the engine reports OOM.

Lupa mocks only; they do not replace a FAF runtime profile.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import MOCKS, JOB_MOCKS, SIM_SOURCE
from test_staffing_ui import MOCKS as UI_MOCKS, LOCALE_SOURCE, UI_SOURCE


ROOT = Path(__file__).resolve().parents[1]
SIM_PATH = ROOT / "lua/sim/domain_visual_prototype.lua"
UI_PATH = ROOT / "lua/ui/game/domain_visual_prototype.lua"

DOMAIN = r"""
sourceArmy = 1
GameTick = function() return 1000 end
Create({ Active = true, Polygon = { { 10, 0, 10 }, { 90, 0, 10 }, { 90, 0, 90 }, { 10, 0, 90 } } })
"""


class SimMemoryPressureTests(unittest.TestCase):
    def runtime(self, prelude=""):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        if prelude:
            lua.execute(prelude)
        lua.execute(SIM_SOURCE)
        lua.execute(DOMAIN)
        return lua

    def test_scan_reuses_shared_pcall_readers(self):
        """Every scan pass used to allocate 11 closures per structure through
        `pcall(function() return unit:GetHealth() end)` (measured: 667 distinct
        pcall functions for 50 structures, 3417 for 300). Counting distinct
        function values handed to pcall during a pass pins that allocation
        pressure directly: with shared readers the count is independent of the
        number of structures.
        """
        lua = self.runtime(r"""
rawPcall = pcall
pcallFunctions = {}
pcall = function(fn, ...)
    if type(fn) == "function" then
        pcallFunctions[fn] = true
    end
    return rawPcall(fn, ...)
end
populateStructures = function(count)
    for i = 1, count do
        local u = makeStructure(
            { 15 + math.mod(i * 7, 70), 0, 15 + math.mod(i * 11, 70) },
            { Army = 1, Bp = 'ueb0101', Hp = 100, Built = true }
        )
        u.EntityId = tostring(10000 + i)
        table.insert(ArmyBrains[1].Structures, u)
    end
end
countPassClosures = function()
    pcallFunctions = {}
    for sliceIndex = 0, 9 do
        RosterTickSlice(sliceIndex)
    end
    local unique = 0
    for _ in pairs(pcallFunctions) do unique = unique + 1 end
    return unique
end
""")
        lua.execute(r"""
for i = 1, 5 do
    table.insert(ArmyBrains[1].Engineers, makeJobEngineer({ 20 + i, 0, 20 + i }))
end
populateStructures(50)
local small = countPassClosures()
populateStructures(100)
local large = countPassClosures()
assert(large <= small and large <= 80,
    "pass closures must not grow with structures (50: " .. tostring(small)
    .. ", 150: " .. tostring(large) .. ")")
assert(small <= 80, "one scan pass created " .. tostring(small) .. " distinct pcall functions")
assert(jobMetrics().StructuresSeen >= 150, "the passes must really scan the structures")
""")

    def test_out_of_memory_pauses_the_scan_and_recovers_after_cooldown(self):
        """On `out of memory` the monitor must bow out, stop allocating pass
        memos and stay paused until the sim clock has advanced a full cooldown,
        instead of failing again every 5 s on an exhausted heap.
        """
        lua = self.runtime()
        lua.execute(r"""
assert(table.getn(threads) == 1, "Create must fork the roster monitor")

-- An allocation failure during the domain scan: Publish writes into the Sync
-- queue, which is inside the domain's pcall and outside any inner pcall.
rawInsert = table.insert
table.insert = function(target, ...)
    if target == Sync.FafBaseDomainsE2 then
        error("out of memory")
    end
    return rawInsert(target, ...)
end
-- An engineer inside the domain makes AutoRecruitForDomain publish staffing
-- during the very first slice.
ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }
-- Bounded sentinel: on the old code the monitor kept looping after OOM.
local waits = 0
WaitTicks = function(ticks)
    waits = waits + 1
    if waits > 30 then error("monitor did not pause on OOM") end
end
""")
        lua.execute(r"""
local ok, err = pcall(threads[1])
assert(ok, "the monitor must exit cleanly on OOM, got " .. tostring(err))
-- The heap pressure is over; later user actions can allocate again.
table.insert = rawInsert
local footprint = GetMemoryFootprint()
assert(footprint.OomPaused == true, "OOM must pause the roster scan")
assert(footprint.OomPauseClock == "tick", "the cooldown uses the sim clock")
assert(footprint.OomPauseUntil == 1600, "the cooldown is 600 ticks, got " .. tostring(footprint.OomPauseUntil))

-- A user action during the cooldown must not fork another scan thread.
Create({ Active = true, Polygon = { { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 } } })
assert(table.getn(threads) == 1, "no new monitor thread during the OOM cooldown")

-- Once the cooldown has elapsed, a user action re-arms the monitor.
GameTick = function() return 1600 end
Create({ Active = true, Polygon = { { 40, 0, 40 }, { 60, 0, 40 }, { 60, 0, 60 }, { 40, 0, 60 } } })
assert(table.getn(threads) == 2, "the monitor must resume after the cooldown")
assert(GetMemoryFootprint().OomPaused == false, "the OOM pause is cleared")
""")

    def test_out_of_memory_logs_one_static_line(self):
        lua = self.runtime()
        lua.execute(r"""
rawInsert = table.insert
table.insert = function(target, ...)
    if target == Sync.FafBaseDomainsE2 then
        error("out of memory")
    end
    return rawInsert(target, ...)
end
ArmyBrains[1].Engineers = { makeJobEngineer({ 20, 0, 20 }) }
for sliceIndex = 0, 9 do
    pcall(RosterTickSlice, sliceIndex)
end
local oomLogs = 0
for _, message in pairs(logs) do
    if string.find(message, "out of memory", 1, true) then
        oomLogs = oomLogs + 1
    end
end
assert(oomLogs == 1, "exactly one static OOM notice, got " .. tostring(oomLogs))
assert(GetMemoryFootprint().OomPaused == true)
""")

    def test_dead_excluded_engineers_and_cancel_guards_are_pruned(self):
        """AutoExcluded and ClearedPass are keyed by unit/cancel and used to
        grow without bound over a long match; dead engineers were never pruned
        from AutoExcluded, so each one anchored its unit table in memory.
        """
        lua = self.runtime()
        lua.execute(r"""
local eng = makeJobEngineer({ 20, 0, 20 })
ArmyBrains[1].Engineers = { eng }
RosterTickSlice(0)

-- Manual staff click on the same domain releases the auto-recruited engineer
-- and puts it into AutoExcluded.
AssignSelected(
    { Position = { 20, 0, 20 } },
    { eng },
    SecureUnits
)
assert(GetMemoryFootprint().AutoExcluded == 1, "the released engineer is excluded")

-- A demolition cancel guard is remembered for the tick.
local struct = makeStructure({ 25, 0, 25 }, { Army = 1, Bp = 'ueb0101', Hp = 100, Built = true })
table.insert(ArmyBrains[1].Structures, struct)
MarkOwnerSelfDestruct({ struct }, true)
struct.SelfDestructThread = {}
MarkOwnerSelfDestruct({ struct }, false)
assert(GetMemoryFootprint().ClearedPass == 1, "the cancel guard is recorded")

-- Both units die. A few passes later neither may be retained.
eng.Dead = true
eng.Exists = false
struct.Dead = true
struct.Exists = false
for _ = 1, 15 do
    for sliceIndex = 0, 9 do
        RosterTickSlice(sliceIndex)
    end
end
local footprint = GetMemoryFootprint()
assert(footprint.AutoExcluded == 0, "dead excluded engineers must be pruned, got " .. tostring(footprint.AutoExcluded))
assert(footprint.ClearedPass == 0, "expired cancel guards must be pruned, got " .. tostring(footprint.ClearedPass))
""")

    def test_memory_guards_are_present(self):
        source = SIM_PATH.read_text(encoding="utf-8")
        self.assertIn("RosterWatch.IsOom", source)
        self.assertIn("Cascade.Read = {", source)
        self.assertIn("Approval.OnReclaimedCallback", source)
        self.assertIn("Approval.OnKilledCallback", source)
        self.assertIn("for unit in pairs(domain.AutoExcluded or {}) do", source)


class UiMemoryPressureTests(unittest.TestCase):
    def runtime(self, prelude=""):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(UI_MOCKS)
        if prelude:
            lua.execute(prelude)
        lua.globals().DomainLocaleModule = lua.execute(LOCALE_SOURCE)
        prototype = lua.execute(
            UI_SOURCE + "\nreturn { ProcessSync = ProcessSync, AnimateVisuals = AnimateVisuals }"
        )
        lua.globals().prototype = prototype
        return lua

    def test_pulse_animation_reuses_one_closure(self):
        """The v66 pulse band created one closure per band per frame (8 per hot
        domain x 30 updates/s). Reusing a shared updater keeps the distinct
        pcall function count constant across animation frames.
        """
        lua = self.runtime(r"""
rawPcall = pcall
pcallFunctions = {}
pcall = function(fn, ...)
    if type(fn) == "function" then
        pcallFunctions[fn] = true
    end
    return rawPcall(fn, ...)
end
""")
        lua.execute(r"""
WorldViewManager.GetWorldViews = function() return { Main = {} } end
prototype.ProcessSync({ {
    Action = "upsert",
    Domain = {
        Id = 1, Owner = 1, Active = true, StaffCount = 0, StaffTarget = 3,
        Polygon = { { 10, 0, 10 }, { 90, 0, 10 }, { 90, 0, 90 }, { 10, 0, 90 } },
    },
} })
local function uniqueClosures()
    local count = 0
    for _ in pairs(pcallFunctions) do count = count + 1 end
    return count
end
prototype.AnimateVisuals(0.016)
prototype.AnimateVisuals(0.016)
local baseline = uniqueClosures()
for _ = 1, 10 do
    prototype.AnimateVisuals(0.016)
end
local after = uniqueClosures()
assert(after == baseline,
    "animation allocated new closures (baseline " .. tostring(baseline)
    .. ", after 12 frames " .. tostring(after) .. ")")
assert(baseline <= 15, "animation used " .. tostring(baseline) .. " distinct pcall functions")
""")

    def test_upsert_destroys_previous_bracket_shapes(self):
        """Brackets and ticks are separate world controls; on every domain
        upsert the old ones must be destroyed along with the outline shapes.
        """
        lua = self.runtime()
        lua.execute(r"""
WorldViewManager.GetWorldViews = function() return { Main = {} } end
local payload = { {
    Action = "upsert",
    Domain = {
        Id = 1, Owner = 1, Active = true, StaffCount = 0, StaffTarget = 3,
        Polygon = { { 10, 0, 10 }, { 90, 0, 10 }, { 90, 0, 90 }, { 10, 0, 90 } },
    },
} }
prototype.ProcessSync(payload)
local firstCount = table.getn(Shapes)
assert(firstCount == 24, "a hot domain creates 24 shapes, got " .. tostring(firstCount))
prototype.ProcessSync(payload)
assert(table.getn(Shapes) == 48, "two upserts create 48 shapes total, got " .. tostring(table.getn(Shapes)))
local alive = 0
for _, shape in pairs(Shapes) do
    if not shape.destroyed then alive = alive + 1 end
end
assert(alive == firstCount, "only the newest domain's shapes stay alive, got " .. tostring(alive))
""")

    def test_ui_destroys_brackets_in_source(self):
        source = UI_PATH.read_text(encoding="utf-8")
        self.assertIn("for _, bracket in pairs(visual.Brackets or {}) do", source)


if __name__ == "__main__":
    unittest.main(verbosity=2)
