"""The hooks must survive a UI module that failed to compile.

game_28256324 showed what happens when they do not: FAF hands back an *empty*
module table (still truthy), and reading a missing member of it raises the
strict-globals error ``access to nonexistent global variable "..."``. In that
session the world-view hook produced 4 765 such errors, one per mouse event, and
the hotkey raised ``access to nonexistent global variable "ToggleCreateMode"``
instead of just doing nothing.

These tests load each real hook file from ``hook/`` into a Lua 5.1 sandbox with
a module table that raises on any unknown member, and assert that every entry
point stays quiet: no exception, one clear warning, and the stock behaviour kept
(the stock world-view handler still runs, the game UI still creates).
"""

import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
WORLDVIEW_HOOK = (ROOT / "hook/lua/ui/controls/worldview.lua").read_text()
USERSYNC_HOOK = (ROOT / "hook/lua/UserSync.lua").read_text()
MISCKEYACTIONS_HOOK = (ROOT / "hook/lua/keymap/misckeyactions.lua").read_text()
GAMEMAIN_HOOK = (ROOT / "hook/lua/ui/game/gamemain.lua").read_text()

COMMON_PRELUDE = r"""
warnings = {}
WARN = function(message) table.insert(warnings, message) end
__active_mods = {
    { uid = "supreme_commander_domain_23", location = "/mock-mod" },
}
loginWarnings = 0
"""

# A module table that only raises when a member is read -- exactly how FAF's
# strict globals behave for a file that never compiled.
STRICT_EMPTY_MODULE = r"""
BrokenCalls = 0
function MakeStrictEmptyModule()
    local module = {}
    setmetatable(module, {
        __index = function(self, key)
            BrokenCalls = BrokenCalls + 1
            error('access to nonexistent global variable "' .. tostring(key) .. '"')
        end,
    })
    return module
end
function ImportReturnsBrokenModule(path)
    if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then
        return MakeStrictEmptyModule()
    end
    error("unexpected import: " .. tostring(path))
end
"""

VALID_MODULE = r"""
Called = {}
function ImportReturnsValidModule(path)
    if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then
        return {
            ToggleCreateMode = function() table.insert(Called, "draw") end,
            ToggleDeleteMode = function() table.insert(Called, "delete") end,
            HandleWorldViewEvent = function(self, event) return true end,
            ShouldConsumeWorldEvent = function(event) return true end,
            ProcessSync = function(events) table.insert(Called, "sync") end,
            CreateButtons = function(parent) table.insert(Called, "buttons") end,
            OnUIDestroyed = function() table.insert(Called, "destroy") end,
            SetOverlayHidden = function(hidden) table.insert(Called, "overlay") end,
        }
    end
    error("unexpected import: " .. tostring(path))
end
"""


def to_list(lua_table):
    """Lua tables are 1-based; copy one into a Python list."""
    return [lua_table[index] for index in range(1, len(lua_table) + 1)]


class HookResilienceTests(unittest.TestCase):
    def broken_runtime(self, prelude="", importer="ImportReturnsBrokenModule"):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(COMMON_PRELUDE)
        lua.execute(STRICT_EMPTY_MODULE)
        lua.execute(VALID_MODULE)
        lua.execute(f"import = {importer}")
        if prelude:
            lua.execute(prelude)
        return lua

    def valid_runtime(self, prelude=""):
        return self.broken_runtime(prelude=prelude, importer="ImportReturnsValidModule")

    def test_hotkey_does_not_raise_when_the_ui_module_did_not_compile(self):
        lua = self.broken_runtime()
        lua.execute(MISCKEYACTIONS_HOOK)
        lua.execute("FafBaseDomainsE2ToggleDrawMode()")
        lua.execute("FafBaseDomainsE2ToggleDeleteMode()")
        warnings = to_list(lua.globals().warnings)
        self.assertEqual(len(warnings), 2, "one warning per entry point")
        self.assertIn("ToggleCreateMode", warnings[0])
        self.assertIn("failed to compile", warnings[0])

        # A second key press must not spam the log again.
        lua.execute("FafBaseDomainsE2ToggleDrawMode()")
        self.assertEqual(len(to_list(lua.globals().warnings)), 2)

    def test_hotkey_calls_the_ui_module_when_it_is_healthy(self):
        lua = self.valid_runtime()
        lua.execute(MISCKEYACTIONS_HOOK)
        lua.execute("FafBaseDomainsE2ToggleDrawMode()")
        lua.execute("FafBaseDomainsE2ToggleDeleteMode()")
        self.assertEqual(to_list(lua.globals().Called), ["draw", "delete"])
        self.assertEqual(to_list(lua.globals().warnings), [])

    def test_world_view_hook_keeps_stock_input_when_the_module_is_broken(self):
        prelude = r"""
            stockCalls = 0
            stockWorldView = { HandleEvent = function(self, event) stockCalls = stockCalls + 1 return false end }
            WorldView = stockWorldView
            ClassUI = function(base)
                return function(methods)
                    methods.__index = function(self, key)
                        local value = rawget(methods, key)
                        if value ~= nil then return value end
                        return base[key]
                    end
                    return methods
                end
            end
        """
        lua = self.broken_runtime(prelude=prelude)
        lua.execute(WORLDVIEW_HOOK)
        lua.execute(
            r"""
            local view = {}
            for i = 1, 50 do
                WorldView.HandleEvent(view, { Type = "MouseMotion", MouseX = i, MouseY = i })
            end
            assert(stockCalls == 50)
            """
        )
        warnings = to_list(lua.globals().warnings)
        self.assertEqual(len(warnings), 1, "the lookup is cached, so the log gets one line")
        self.assertIn("HandleWorldViewEvent", warnings[0])

    def test_world_view_hook_still_consumes_clicks_when_the_module_is_healthy(self):
        prelude = r"""
            stockCalls = 0
            stockWorldView = { HandleEvent = function(self, event) stockCalls = stockCalls + 1 return false end }
            WorldView = stockWorldView
            ClassUI = function(base)
                return function(methods)
                    methods.__index = function(self, key)
                        local value = rawget(methods, key)
                        if value ~= nil then return value end
                        return base[key]
                    end
                    return methods
                end
            end
        """
        lua = self.valid_runtime(prelude=prelude)
        lua.execute(WORLDVIEW_HOOK)
        handled = lua.execute('return WorldView.HandleEvent({}, { Type = "ButtonPress" })')
        self.assertTrue(handled)
        self.assertEqual(lua.globals().stockCalls, 0)

    def test_sync_callback_ignores_a_broken_ui_module(self):
        prelude = r"""
            syncCallbacks = {}
            AddOnSyncHashedCallback = function(callback) syncCallbacks[#syncCallbacks + 1] = callback end
        """
        lua = self.broken_runtime(prelude=prelude)
        lua.execute(USERSYNC_HOOK)
        lua.execute("syncCallbacks[1]({ { Action = 'upsert' } })")
        warnings = to_list(lua.globals().warnings)
        self.assertEqual(len(warnings), 1)
        self.assertIn("ProcessSync", warnings[0])

    def test_game_ui_reports_a_broken_module_once_and_keeps_creating_the_interface(self):
        prelude = r"""
            dialogs = {}
            createUiCalls = 0
            import = function(path)
                if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then
                    return ImportReturnsBrokenModule(path)
                end
                if path == "/lua/ui/uiutil.lua" then
                    return { ShowInfoDialog = function(parent, text) table.insert(dialogs, text) end }
                end
                if path == "/lua/keymap/keymapper.lua" then
                    return { GetKeyMappings = function() return {} end }
                end
                error("unexpected import: " .. tostring(path))
            end
            CreateUI = function(isReplay) createUiCalls = createUiCalls + 1 end
            HideGameUI = function(state) end
            GetGameParent = function() return {} end
            gameUIHidden = false
            AddOnUIDestroyedFunction = function(fn) end
            IN_AddKeyMapTable = function(table_) end
            import_lua50_len_check = true
        """
        lua = self.broken_runtime(prelude=prelude)
        lua.execute(GAMEMAIN_HOOK)
        lua.execute(
            r"""
            CreateUI(false)
            CreateUI(false)
            HideGameUI(true)
            assert(createUiCalls == 2, "stock CreateUI still runs on every call")
            """
        )
        dialogs = to_list(lua.globals().dialogs)
        self.assertEqual(len(dialogs), 1, "the player is told once, not per frame")
        self.assertIn("did not load its interface", dialogs[0])
        warnings = to_list(lua.globals().warnings)
        self.assertEqual(len(warnings), 1)
        self.assertIn("CreateButtons", warnings[0])

    def test_game_ui_builds_the_panel_when_the_module_is_healthy(self):
        prelude = r"""
            dialogs = {}
            createUiCalls = 0
            destroyedCallbacks = {}
            import = function(path)
                if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then
                    return ImportReturnsValidModule(path)
                end
                if path == "/lua/ui/uiutil.lua" then
                    return { ShowInfoDialog = function(parent, text) table.insert(dialogs, text) end }
                end
                if path == "/lua/keymap/keymapper.lua" then
                    return { GetKeyMappings = function() return {} end }
                end
                error("unexpected import: " .. tostring(path))
            end
            CreateUI = function(isReplay) createUiCalls = createUiCalls + 1 end
            HideGameUI = function(state) end
            GetGameParent = function() return {} end
            gameUIHidden = false
            AddOnUIDestroyedFunction = function(fn) table.insert(destroyedCallbacks, fn) end
            IN_AddKeyMapTable = function(table_) end
        """
        lua = self.valid_runtime(prelude=prelude)
        lua.execute(GAMEMAIN_HOOK)
        lua.execute(
            r"""
            CreateUI(false)
            destroyedCallbacks[1]()
            """
        )
        self.assertEqual(to_list(lua.globals().Called), ["buttons", "overlay", "destroy"])
        self.assertEqual(to_list(lua.globals().dialogs), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
