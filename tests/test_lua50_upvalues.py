"""Guard mod sources against Lua 5.0's 32-upvalues-per-function limit.

game_28256324 (a real FAF session, v23) proved the failure mode:

    SCR_LuaDoFileConcat: Loading ".../lua/ui/game/domain_visual_prototype.lua"
    failed: domain_visual_prototype.lua(1726): too many upvalues (limit=32)

Lua 5.0 compiles a function with at most 32 upvalues (outer locals it closes
over). ``CreateButtons`` referenced every panel local at once, crossed the
limit and the *whole UI file* stopped loading -- no panel, no buttons, no
overlay, no error dialog, just a warning in the log. Lupa runs Lua 5.1, whose
limit is 60, so ``test_lua_syntax`` compiles that file happily; that is why the
regression survived from v19 to v23.

This lint walks the shipped sources, finds every function body with a small
block-matching scanner and counts the names it closes over. It is a
conservative estimate (a name is counted when it matches a ``local`` declared
outside the function and is not re-declared inside it), so it can only
overestimate -- a green result cannot hide a real overflow of that shape.
"""

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

SOURCE_FILES = (
    sorted((REPO_ROOT / "lua").rglob("*.lua"))
    + sorted((REPO_ROOT / "hook").rglob("*.lua"))
    + [REPO_ROOT / "mod_info.lua"]
)

LUA50_UPVALUE_LIMIT = 32

LUA_KEYWORDS = frozenset(
    "and break do else elseif end false for function if in local nil not or "
    "repeat return then true until while".split()
)

_NAME = r"[A-Za-z_][A-Za-z0-9_]*"


def strip_comments_and_strings(line):
    """Drop comments and string literals so keywords inside them are ignored."""
    out = []
    quote = None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote is not None:
            if ch == "\\":
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if line.startswith("--", i):
            break
        if ch in "\"'":
            quote = ch
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def find_outside_declarations(lines):
    """Names that a function body could close over: every local and parameter."""
    names = set()
    for raw in lines:
        code = strip_comments_and_strings(raw)
        for match in re.finditer(r"\blocal\s+function\s+(" + _NAME + r")", code):
            names.add(match.group(1))
        for match in re.finditer(r"\blocal\s+(.+)$", code):
            for part in match.group(1).split(","):
                declared = re.match(r"\s*(" + _NAME + r")", part)
                if declared:
                    names.add(declared.group(1))
        signature = re.search(r"\bfunction\b[^()]*\((.*?)\)", code)
        if signature:
            for part in signature.group(1).split(","):
                parameter = re.match(r"\s*(" + _NAME + r")", part)
                if parameter:
                    names.add(parameter.group(1))
    return names


def declarations_by_line(lines):
    """Snapshot of the names declared *before* each line (locals, parameters).

    Lua scoping matters: a ``local`` declared below a function is a plain global
    from that function's point of view, so only earlier declarations can be
    closed over.
    """
    snapshots = []
    declared = set()
    for raw in lines:
        snapshots.append(frozenset(declared))
        code = strip_comments_and_strings(raw)
        for match in re.finditer(r"\blocal\s+function\s+(" + _NAME + r")", code):
            declared.add(match.group(1))
        for match in re.finditer(r"\blocal\s+(.+)$", code):
            for part in match.group(1).split(","):
                name = re.match(r"\s*(" + _NAME + r")", part)
                if name:
                    declared.add(name.group(1))
    return snapshots


def iter_functions(source):
    """Yield {name, line, body} for every function, nested ones included."""
    lines = source.splitlines()
    snapshots = declarations_by_line(lines)
    stack = []          # open blocks: ("function", entry) or ("block", None)
    functions = []
    for number, raw in enumerate(lines, start=1):
        code = strip_comments_and_strings(raw)
        # "for ... do" and "while ... do" open one block, not two.
        without_loop_do = re.sub(r"\b(for|while)\b[^\n]*?\bdo\b", r"\1", code)
        function_match = re.search(r"\bfunction\b\s*(" + _NAME + r"(?:[.:]" + _NAME + r")?)?", code)
        for _ in range(len(re.findall(r"\b(function|if|for|while|repeat)\b", without_loop_do))
                       + len(re.findall(r"\bdo\b", without_loop_do))):
            stack.append(None)
        if function_match is not None:
            # the "function" keyword block is the innermost one just pushed
            for index in range(len(stack) - 1, -1, -1):
                if stack[index] is None:
                    entry = {
                        "name": function_match.group(1) or "<anonymous>",
                        "line": number,
                        "body": [],
                    }
                    stack[index] = ("function", entry)
                    functions.append(entry)
                    break
        for open_block in stack:
            if open_block is not None and open_block[0] == "function":
                open_block[1]["body"].append(code)
        closes = len(re.findall(r"\bend\b", code)) + len(re.findall(r"\buntil\b", code))
        for _ in range(closes):
            if stack:
                stack.pop()
    for entry in functions:
        entry["outside"] = snapshots[entry["line"] - 1]
    return functions, snapshots


def count_upvalues(entry, outside=None):
    """Estimate how many outer names one function body closes over."""
    if outside is None:
        outside = entry["outside"]
    body = "\n".join(entry["body"])
    own = set(re.findall(r"\blocal\s+(?:function\s+)?(" + _NAME + r")", body))
    signature = re.match(r"\s*function\b[^()]*\((.*?)\)", body)
    if signature:
        for part in signature.group(1).split(","):
            parameter = re.match(r"\s*(" + _NAME + r")", part)
            if parameter:
                own.add(parameter.group(1))
    for loop in re.finditer(r"\bfor\s+([^\n]*?)\b(in|do)\b", body):
        for part in loop.group(1).split(","):
            variable = re.match(r"\s*(" + _NAME + r")", part)
            if variable:
                own.add(variable.group(1))
    counted = set()
    for name in outside:
        if name in LUA_KEYWORDS:
            continue
        if name in own:
            continue
        if re.search(r"\b" + re.escape(name) + r"\b", body):
            counted.add(name)
    return counted


def over_limit_functions(path):
    """Return [(line, name, count), ...] for functions above the Lua 5.0 limit."""
    functions, _snapshots = iter_functions(path.read_text())
    found = []
    for entry in functions:
        counted = count_upvalues(entry)
        if len(counted) > LUA50_UPVALUE_LIMIT:
            found.append((entry["line"], entry["name"], len(counted)))
    return found


class Lua50UpvalueLimitTests(unittest.TestCase):
    def test_every_function_stays_inside_the_lua50_upvalue_limit(self):
        offenders = []
        for path in SOURCE_FILES:
            for line, name, count in over_limit_functions(path):
                offenders.append(
                    f"{path.relative_to(REPO_ROOT)}:{line} {name} closes over {count} "
                    f"outer names (Lua 5.0 allows {LUA50_UPVALUE_LIMIT})"
                )
        self.assertEqual(offenders, [], "\n".join(offenders))

    def test_the_lint_detects_the_v23_breakage_shape(self):
        """A function closing over 33 module locals must be reported."""
        declarations = "\n".join(f"local Local{i} = {i}" for i in range(33))
        body = "\n".join(f"    Use{i} = Local{i}" for i in range(33))
        source = declarations + "\nlocal Use\nfunction TooWide()\n" + body + "\nend\n"
        functions, _snapshots = iter_functions(source)
        wide = [entry for entry in functions if entry["name"] == "TooWide"]
        self.assertEqual(len(wide), 1, "the scanner must find TooWide")
        self.assertEqual(len(count_upvalues(wide[0])), 33)


if __name__ == "__main__":
    unittest.main(verbosity=2)
