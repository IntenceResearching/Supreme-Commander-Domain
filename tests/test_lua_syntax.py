"""Compile every mod Lua source with Lupa's embedded Lua 5.1 parser."""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]


class LuaSyntaxTests(unittest.TestCase):
    def test_all_mod_lua_files_compile(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        compile_source = lua.eval(
            "function(source, name) "
            "local chunk, err = loadstring(source, name); "
            "return chunk ~= nil, err "
            "end"
        )

        paths = sorted(ROOT.rglob("*.lua"))
        self.assertTrue(paths, "No Lua source files were found")
        for path in paths:
            compiled, error = compile_source(path.read_text(), str(path))
            self.assertTrue(compiled, f"Lua syntax error in {path}: {error}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
