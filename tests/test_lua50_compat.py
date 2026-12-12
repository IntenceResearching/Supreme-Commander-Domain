"""Guard mod sources against Lua 5.1+ constructs that FAF's Lua 5.0 rejects.

FA runs Lua 5.0.1 (LuaPlus build 1081): there is no ``#`` length operator
(use ``string.len``/``table.getn``) and no ``%`` modulo operator (use
``math.mod``). Lupa compiles the suite under Lua 5.1, so syntax compilation
alone cannot catch those constructs -- game_28251213 proved it: a ``#`` in
the uid-prefix lookup broke the gamemain.lua hook concat at runtime
(``unexpected symbol near 'local'``), the game UI never started and the
engine crashed. This lint scans the shipped sources (string- and
comment-aware) so the mistake cannot come back.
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

_LENGTH_OPERATOR = re.compile(r"#[A-Za-z_(]")
_MODULO_OPERATOR = re.compile(r"%")


def find_lua50_violations(text):
    """Return [(line_number, reason), ...] for Lua 5.1-only operators.

    Walks the file with a small state machine so string literals and
    comments (short and long) never trigger a false positive.
    """
    violations = []
    state = "code"  # code | squote | dquote | long_string | line_comment | long_comment
    line = 1
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "\n":
            line += 1
            if state == "line_comment":
                state = "code"
            i += 1
            continue
        if state == "code":
            if ch == "-" and nxt == "-":
                if text.startswith("--[[", i):
                    state = "long_comment"
                    i += 4
                    continue
                state = "line_comment"
                i += 2
                continue
            if ch == "[" and nxt == "[":
                state = "long_string"
                i += 2
                continue
            if ch == "'":
                state = "squote"
                i += 1
                continue
            if ch == '"':
                state = "dquote"
                i += 1
                continue
            if ch == "#":
                match = _LENGTH_OPERATOR.match(text, i)
                if match:
                    violations.append(
                        (line, "Lua 5.0 has no # length operator; use string.len()")
                    )
                    i = match.end()
                    continue
            if ch == "%":
                violations.append(
                    (line, "Lua 5.0 has no % modulo operator; use math.mod()")
                )
            i += 1
            continue
        if state in ("squote", "dquote"):
            if ch == "\\":
                i += 2
                continue
            if (state == "squote" and ch == "'") or (state == "dquote" and ch == '"'):
                state = "code"
            i += 1
            continue
        if state in ("long_string", "long_comment"):
            if ch == "]" and nxt == "]":
                state = "code"
                i += 2
                continue
            i += 1
            continue
        # line_comment: consumed at the newline branch
        i += 1
    return violations


class Lua50CompatibilityTests(unittest.TestCase):
    def test_sources_avoid_lua51_only_operators(self):
        self.assertEqual(
            [path.name for path in SOURCE_FILES if not path.is_file()],
            [],
            "expected shipped Lua sources were not found",
        )
        problems = []
        for path in SOURCE_FILES:
            text = path.read_text(encoding="utf-8")
            for lineno, reason in find_lua50_violations(text):
                rel = path.relative_to(REPO_ROOT)
                problems.append(f"{rel}:{lineno}: {reason}")
        self.assertEqual(
            problems,
            [],
            "FA runs Lua 5.0.1 -- these constructs break the in-game concat:\n"
            + "\n".join(problems),
        )


if __name__ == "__main__":
    unittest.main()
