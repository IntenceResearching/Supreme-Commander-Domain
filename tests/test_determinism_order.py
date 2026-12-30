"""[DESYNC-FIX Z1/Z2] T3 and T4: behavioural order tests on the real sim text.

RecruitWork and the Z1 comparator helpers are local to the sim file, so the test
extracts them VERBATIM from lua/sim/domain_visual_prototype.lua (slice between
markers) and runs them under lupa (Lua 5.1; not the engine's Lua 5.0).
Mocks: GetDomainCenter (returns the domain's centre) and Memo = false.
"""
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
SIM = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text(encoding="utf-8")


def extract(start_marker, end_marker_after):
    start = SIM.index(start_marker)
    end_marker = SIM.index(end_marker_after, start)
    end = SIM.index("\nend\n", end_marker) + len("\nend\n")
    return SIM[start:end]


COMPARE_HELPERS = extract("local function CompareNilLast(a, b)", "local function CompareEntityOrder")
RECRUIT_POINT = extract("local function RecruitWorkPoint(position, x, z)", "local function RecruitWorkPoint")
RECRUIT_OPEN = extract("function RecruitWork.Open(domain)", "function RecruitWork.Open")


T3_CHUNK = COMPARE_HELPERS + r"""
local function build()
    local e = {}
    local function add(id, pos) table.insert(e, { id = id, pos = pos }) end
    add(3, { 1, 0, 1 })
    add(3, { 2, 0, 9 })
    add(3, false)
    add(1, { 5, 0, 5 })
    add(2, { 5, 0, 5 })
    add(2, { 5, 0, 5 })          -- equal keys: interchangeable
    add(nil, { 0, 0, 0 })
    add(nil, { 0, 0, 0 })        -- equal keys
    add(nil, { -4, 0, 2 })
    add(nil, false)
    add(4, { -1, 0, 7 })
    add(6, { 9, 0, -3 })
    add(6, { 9, 0, -2 })
    add(5, false)
    return e
end

local function cmp(a, b)
    return CompareEntityOrder(a.id, a.pos, b.id, b.pos) < 0
end

local function serialise(list)
    local out = {}
    for i = 1, table.getn(list) do
        local a = list[i]
        local p = a.pos
        local px = p and p[1] or "nil"
        local pz = p and p[3] or "nil"
        table.insert(out, tostring(a.id) .. ":" .. tostring(px) .. ":" .. tostring(pz))
    end
    return table.concat(out, " ")
end

local function sorted_from(order)
    local base = build()
    local list = {}
    for i = 1, table.getn(order) do
        table.insert(list, base[order[i]])
    end
    table.sort(list, cmp)
    return serialise(list)
end

local n = table.getn(build())
local forward, backward, rotated = {}, {}, {}
for i = 1, n do
    forward[i] = i
    backward[i] = n - i + 1
    rotated[i] = (i % n) + 1
end

-- antisymmetry, and equality only for identical keys
violations = 0
equal_pairs = 0
local base = build()
for i = 1, n do
    for j = 1, n do
        local a, b = base[i], base[j]
        local ab, ba = cmp(a, b), cmp(b, a)
        if ab and ba then violations = violations + 1 end
        local key = CompareEntityOrder(a.id, a.pos, b.id, b.pos)
        if key == 0 then
            equal_pairs = equal_pairs + 1
            if ab or ba then violations = violations + 1 end
        elseif ab == ba then
            violations = violations + 1
        end
    end
end

result_forward = sorted_from(forward)
result_backward = sorted_from(backward)
result_rotated = sorted_from(rotated)
"""


T4_CHUNK = RECRUIT_POINT + r"""
local RecruitWork = {}
Memo = false
local function GetDomainCenter(domain)
    return { domain.cx, 0, domain.cz }
end
""" + RECRUIT_OPEN + r"""
local function domain_with(order)
    -- 12 jobs on the radius-5 ring (equal LegSq = 25) and 2 nearer ones.
    local ring = { {5,0},{-5,0},{0,5},{0,-5},{3,4},{-3,4},{3,-4},{-3,-4},{4,3},{-4,3},{4,-3},{-4,-3} }
    local jobs = {}
    local specs = {}
    for _, p in ipairs(ring) do table.insert(specs, { p[1], p[2] }) end
    table.insert(specs, { 1, 0 })    -- LegSq 1
    table.insert(specs, { 0, 2 })    -- LegSq 4
    for i = 1, table.getn(order) do
        local s = specs[order[i]]
        jobs["job:" .. order[i]] = { Pos = { s[1], 0, s[2] } }
    end
    return { Id = 1, cx = 0, cz = 0, Jobs = jobs }
end

local function keys_of(list)
    local out = {}
    for i = 1, table.getn(list) do
        local p = list[i].Job.Pos
        table.insert(out, p[1] .. "," .. p[3])
    end
    return table.concat(out, " ")
end

local function open_with(order)
    local list = RecruitWork.Open(domain_with(order))
    return list
end

local fwd, rev = {}, {}
for i = 1, 14 do fwd[i] = i; rev[i] = 15 - i end
open_fwd = open_with(fwd)
open_rev = open_with(rev)
count_fwd = table.getn(open_fwd)
count_rev = table.getn(open_rev)
keys_fwd = keys_of(open_fwd)
keys_rev = keys_of(open_rev)
"""


class ZoneOneOrderTests(unittest.TestCase):
    """T3 (Z1): comparator helpers from the real file."""

    def test_order_does_not_depend_on_input_order(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(T3_CHUNK)
        forward = lua.eval("result_forward")
        self.assertEqual(lua.eval("result_backward"), forward)
        self.assertEqual(lua.eval("result_rotated"), forward)

    def test_comparator_is_antisymmetric_and_equal_only_for_equal_keys(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(T3_CHUNK)
        self.assertEqual(lua.eval("violations"), 0)
        self.assertGreater(lua.eval("equal_pairs"), 0)


class ZoneTwoRecruitOrderTests(unittest.TestCase):
    """T4 (Z2): 14 jobs, 12 with equal LegSq, cap 12, two input orders."""

    def test_same_set_of_jobs_for_two_insertion_orders(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(T4_CHUNK)
        self.assertEqual(lua.eval("count_fwd"), 12)
        self.assertEqual(lua.eval("count_rev"), 12)
        self.assertEqual(lua.eval("keys_fwd"), lua.eval("keys_rev"))

    def test_the_kept_set_is_the_spec_order(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(T4_CHUNK)
        kept = lua.eval("keys_fwd").split(" ")
        # Nearest two (LegSq 1 and 4), then the ring by Pos[1], Pos[3]: the ten
        # smallest (x, z) pairs among the twelve tied ring points.
        self.assertIn("1,0", kept)
        self.assertIn("0,2", kept)
        ring_kept = [k for k in kept if k not in ("1,0", "0,2")]
        self.assertEqual(len(ring_kept), 10)
        expected = sorted(
            ["5,0", "-5,0", "0,5", "0,-5", "3,4", "-3,4", "3,-4", "-3,-4", "4,3", "-4,3", "4,-3", "-4,-3"],
            key=lambda k: (int(k.split(",")[0]), int(k.split(",")[1])),
        )[:10]
        self.assertEqual(sorted(ring_kept, key=lambda k: (int(k.split(",")[0]), int(k.split(",")[1]))),
                         sorted(expected, key=lambda k: (int(k.split(",")[0]), int(k.split(",")[1]))))


if __name__ == "__main__":
    unittest.main()
