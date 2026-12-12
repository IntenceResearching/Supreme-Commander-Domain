"""Lua 5.0 scoping guard: never read a name before its `local` declaration.

game_28256372 proved the cost of this mistake. `CreateVisual` built its table
with ``Detail = detail`` one statement *before* ``local detail = ...``. Under
Lua 5.1 (Lupa) that is silently ``nil``; under FA's strict globals it raises
``access to nonexistent global variable "detail"``, the whole function aborts
and no border or beacon is ever drawn -- the mod looked installed and healthy
while drawing nothing.

The scanner walks every function body statement by statement, tracking which
locals are already in scope, and reports a use of a name that the file declares
as a local only later. Statements are evaluated before their own declarations,
so ``local x = x`` is reported as well.
"""

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

_NAME = r"[A-Za-z_][A-Za-z0-9_]*"

LUA_KEYWORDS = frozenset(
    "and break do else elseif end false for function if in local nil not or "
    "repeat return then true until while".split()
)

SOURCE_FILES = (
    sorted((REPO_ROOT / "lua").rglob("*.lua"))
    + sorted((REPO_ROOT / "hook").rglob("*.lua"))
    + [REPO_ROOT / "mod_info.lua"]
)


def strip_comments_and_strings(line):
    out = []
    quote = None
    index = 0
    while index < len(line):
        char = line[index]
        if quote is not None:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
            index += 1
            continue
        if line.startswith("--", index):
            break
        if char in "\"'":
            quote = char
            index += 1
            continue
        out.append(char)
        index += 1
    return "".join(out)


def local_declarations(code):
    """Names declared on one line: `local a`, `local function b`, `for c in`."""
    names = set()
    for match in re.finditer(r"\blocal\s+function\s+(" + _NAME + r")", code):
        names.add(match.group(1))
    for match in re.finditer(r"\blocal\s+([^=]*)(?:=|$)", code):
        declaration = match.group(1).strip()
        if declaration.startswith("function"):
            continue  # `local function f(...)`: parameters are not locals here
        for part in declaration.split(","):
            candidate = re.match(r"\s*(" + _NAME + r")\s*$", part)
            if candidate:
                names.add(candidate.group(1))
    for match in re.finditer(r"\bfor\s+([^\n]*?)\bdo\b", code):
        header = match.group(1)
        if " in " in header:
            names_part = header.split(" in ", 1)[0]
            for part in names_part.split(","):
                candidate = re.match(r"\s*(" + _NAME + r")\s*$", part)
                if candidate:
                    names.add(candidate.group(1))
        else:
            counter = re.match(r"\s*(" + _NAME + r")\s*=", header)
            if counter:
                names.add(counter.group(1))
    return names


def function_parameters(code):
    signature = re.search(r"\bfunction\b[^()]*\(([^()]*)\)", code)
    if not signature:
        return set()
    names = set()
    for part in signature.group(1).split(","):
        candidate = re.match(r"\s*(" + _NAME + r")", part)
        if candidate:
            names.add(candidate.group(1))
    return names


def reads_only(code):
    """Keep just the part of a statement that is evaluated for its values.

    `local a, b = f(x)` reads f and x, never a or b; the same holds for the
    expressions of a `for` header.
    """
    declaration = re.match(r"\s*local\s+(.*)$", code)
    if declaration:
        rest = declaration.group(1)
        if "=" not in rest:
            return ""
        return rest.split("=", 1)[1]
    loop = re.match(r"\s*for\s+(.*)$", code)
    if loop:
        rest = loop.group(1)
        for marker in (" in ", "="):
            if marker in rest:
                return rest.split(marker, 1)[1]
        return ""
    return code


def used_names(code):
    """Identifiers read on this line, ignoring field access and table keys."""
    code = reads_only(code)
    cleaned = re.sub(r"\.\s*" + _NAME, " ", code)          # obj.field
    cleaned = re.sub(r":\s*" + _NAME, " ", cleaned)         # obj:method
    cleaned = re.sub(r"\b" + _NAME + r"\s*=(?!=)", " ", cleaned)  # key = value
    names = set()
    for match in re.finditer(r"\b" + _NAME + r"\b", cleaned):
        name = match.group(0)
        if name in LUA_KEYWORDS:
            continue
        names.add(name)
    return names


def iter_function_bodies(lines):
    """Yield {name, line, body} for every function; bodies stay inside themselves."""
    stack = []          # open blocks; a function block also carries its entry
    functions = []
    for number, raw in enumerate(lines, start=1):
        code = strip_comments_and_strings(raw)
        without_loop_do = re.sub(r"\b(for|while)\b[^\n]*?\bdo\b", r"\1", code)
        opens = len(re.findall(r"\b(function|if|for|while|repeat)\b", without_loop_do)) \
            + len(re.findall(r"\bdo\b", without_loop_do))
        closes = len(re.findall(r"\bend\b", code)) + len(re.findall(r"\buntil\b", code))

        innermost = False
        for block in reversed(stack):
            if block is not None:
                innermost = block
                break
        if innermost is not False:
            innermost["body"].append(code)

        declaration = re.search(r"\bfunction\b\s*(" + _NAME + r"(?:[.:]" + _NAME + r")?)?", code)
        if declaration:
            entry = {
                "name": declaration.group(1) or "<anonymous>",
                "line": number,
                "body": [code],
            }
            entry["parent"] = next(
                (block for block in reversed(stack) if block is not None), None
            )
            functions.append(entry)
            stack.append(entry)
            opens = max(opens - 1, 0)
        for _ in range(opens):
            stack.append(None)
        for _ in range(closes):
            if stack:
                stack.pop()

    return functions


def module_local_lines(lines):
    """name -> first line of every top-level `local` declaration."""
    result = {}
    for number, raw in enumerate(lines, start=1):
        if raw[:1] in (" ", "\t"):
            continue  # indented: a local of some function, not module scope
        for name in local_declarations(strip_comments_and_strings(raw)):
            result.setdefault(name, number)
    return result


def find_read_before_declaration(path):
    """[(line, function, name), ...] for reads that Lua 5.0 resolves as globals."""
    lines = path.read_text().splitlines()
    module_lines = module_local_lines(lines)
    problems = []
    for entry in iter_function_bodies(lines):
        body = entry["body"]
        # Module-level locals declared above this function are upvalues; locals
        # that belong to *other* functions never are.
        available = {
            name for name, declared_at in module_lines.items()
            if declared_at < entry["line"]
        }

        # Enclosing functions contribute their parameters and the locals they
        # declared before this nested function starts.
        chain = []
        node = entry.get("parent")
        while node is not None:
            chain.append(node)
            node = node.get("parent")
        for ancestor in reversed(chain):
            ancestor_line = strip_comments_and_strings(lines[ancestor["line"] - 1])
            available |= local_declarations(ancestor_line)
            available |= function_parameters(ancestor_line)
            for offset, code in enumerate(ancestor["body"]):
                if ancestor["line"] + offset >= entry["line"]:
                    break
                available |= local_declarations(code)
                available |= function_parameters(code)

        declaration_line = strip_comments_and_strings(lines[entry["line"] - 1])
        # `local function X(...)` puts X in scope before its own body.
        available |= local_declarations(declaration_line)
        available |= function_parameters(declaration_line)
        # Only names that really become locals for this function matter: its
        # own body declarations, plus module-level locals declared below it.
        candidates = set()
        for code in body:
            candidates |= local_declarations(code)
        for name, declared_at in module_lines.items():
            if declared_at > entry["line"]:
                candidates.add(name)

        for offset, code in enumerate(body):
            # Reads are resolved first: `local x = x` reads the outer x.
            for name in used_names(code):
                if name in available or name not in candidates:
                    continue
                problems.append((entry["line"] + offset, entry["name"], name))
            available |= local_declarations(code)
            available |= function_parameters(code)
    return problems


class Lua50ScopingTests(unittest.TestCase):
    def test_no_function_reads_a_local_before_declaring_it(self):
        offenders = []
        for path in SOURCE_FILES:
            for line, function, name in find_read_before_declaration(path):
                offenders.append(
                    f"{path.relative_to(REPO_ROOT)}:{line} in {function}() reads "
                    f"'{name}' before the file declares it as a local - FA's strict "
                    f"globals would raise \"access to nonexistent global variable {name}\""
                )
        self.assertEqual(offenders, [], "\n".join(offenders))

    def test_the_lint_detects_the_createvisual_shape(self):
        source = "\n".join(
            [
                "local function CreateVisual(domain)",
                "    local visual = {",
                "        Detail = detail,",
                "    }",
                "    local detail = 3",
                "    visual.Detail = detail",
                "end",
            ]
        )
        import tempfile

        with tempfile.NamedTemporaryFile("w", suffix=".lua", delete=False) as handle:
            handle.write(source)
            path = Path(handle.name)
        try:
            problems = find_read_before_declaration(path)
        finally:
            path.unlink()
        self.assertEqual(
            [(line, function, name) for line, function, name in problems],
            [(3, "CreateVisual", "detail")],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
