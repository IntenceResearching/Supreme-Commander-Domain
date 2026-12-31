"""[DESYNC-FIX Z1] behavioural test of the inline vanished-list comparator.

The comparator sits inside ScanStructuresForDomain as an anonymous function, so
the test extracts its text VERBATIM from lua/sim/domain_visual_prototype.lua and
runs it under lupa (Lua 5.1; not the engine's Lua 5.0) on synthetic records.
Order: Pos[1], Pos[3], Bp (string), then EntityId of rec.Unit with nil last.
"""
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
SIM = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text(encoding="utf-8")


def extract_comparator():
    marker = SIM.index("table.sort(vanishedList, function(a, b)")
    start = SIM.index("function(a, b)", marker)
    end = SIM.index("\n    end)", start) + len("\n    end")
    return SIM[start:end]


CMP = extract_comparator()
HELPERS = SIM[SIM.index("local function CompareNilLast(a, b)"):]
HELPERS = HELPERS[:HELPERS.index("\nend\n", HELPERS.index("local function CompareEntityOrder")) + len("\nend\n")]

CHUNK = HELPERS + "\ncmp = " + CMP + r"""

function make(x, z, bp, id, hasUnit)
    local rec = { Pos = { x, 0, z }, Bp = bp }
    if hasUnit then rec.Unit = { EntityId = id } end
    return rec
end

function serialise(list)
    local out = {}
    for i = 1, table.getn(list) do
        local r = list[i]
        local id = r.Unit and r.Unit.EntityId
        table.insert(out, r.Pos[1] .. "/" .. r.Pos[3] .. "/" .. tostring(r.Bp) .. "/" .. tostring(id))
    end
    return table.concat(out, " ")
end

function build()
    return {
        make(1, 1, "uea0101", 10, true),
        make(1, 1, "uea0102", 11, true),   -- same Pos, Bp decides
        make(1, 1, "uea0102", 7, true),    -- same Pos+Bp, EntityId decides
        make(1, 1, "uea0102", nil, true),  -- nil EntityId: after the set ones
        make(1, 1, "uea0102", nil, false), -- nil Unit: after the set ones
        make(2, 0, "uea0101", 3, true),
        make(0, 5, "zzz", 1, true),
        make(2, 0, "uea0101", 3, true),    -- equal to the previous one
    }
end

function run_order(order)
    local base = build()
    local list = {}
    for i = 1, table.getn(order) do table.insert(list, base[order[i]]) end
    table.sort(list, cmp)
    return serialise(list)
end

n = table.getn(build())
fwd, rev, rot = {}, {}, {}
for i = 1, n do
    fwd[i] = i; rev[i] = n - i + 1; rot[i] = (i % n) + 1
end
result_fwd = run_order(fwd)
result_rev = run_order(rev)
result_rot = run_order(rot)

violations = 0
equal = 0
local base = build()
for i = 1, n do
    for j = 1, n do
        local ab = cmp(base[i], base[j])
        local ba = cmp(base[j], base[i])
        if ab and ba then violations = violations + 1 end
        if not ab and not ba then equal = equal + 1 end
    end
end
"""


class VanishedComparatorTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(CHUNK)
        return lua

    def test_the_same_order_for_three_input_orders(self):
        lua = self.runtime()
        forward = lua.eval("result_fwd")
        self.assertEqual(lua.eval("result_rev"), forward)
        self.assertEqual(lua.eval("result_rot"), forward)

    def test_expected_key_order(self):
        lua = self.runtime()
        # Pos[1] first (0 before 1 before 2), then Pos[3], then Bp, then EntityId
        # with nil last; entries with equal keys may come in either order.
        self.assertEqual(lua.eval("result_fwd"), " ".join([
            "0/5/zzz/1",
            "1/1/uea0101/10",
            "1/1/uea0102/7",
            "1/1/uea0102/11",
            "1/1/uea0102/nil",
            "1/1/uea0102/nil",
            "2/0/uea0101/3",
            "2/0/uea0101/3",
        ]))

    def test_antisymmetric_and_equal_only_for_equal_keys(self):
        lua = self.runtime()
        self.assertEqual(lua.eval("violations"), 0)
        self.assertGreater(lua.eval("equal"), 0)


if __name__ == "__main__":
    unittest.main()
