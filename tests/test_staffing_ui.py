"""Lupa Lua 5.1 integration mock for the E3 Staff UI-to-Sim callback path."""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
UI_SOURCE = (ROOT / "lua/ui/game/domain_visual_prototype.lua").read_text()
WORLDVIEW_HOOK_SOURCE = (ROOT / "hook/lua/ui/controls/worldview.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end

local function makeClass(base)
    return function(definition)
        definition.__index = definition
        setmetatable(definition, {
            __index = base,
            __call = function(class, ...)
                local instance = setmetatable({}, class)
                if instance.__init then
                    instance:__init(...)
                end
                return instance
            end,
        })
        return definition
    end
end
Class = makeClass
ClassUI = function(base)
    return function(definition)
        return setmetatable(definition, { __index = base })
    end
end

Dragger = {
    __init = function(self) end,
    OnDestroy = function(self) end,
    Destroy = function(self) self:OnDestroy() end,
}
local function makeGroup()
    return {
        Depth = { Set = function(self, value) end },
        DisableHitTest = function(self) end,
        Destroy = function(self) end,
        Hide = function(self) end,
        Show = function(self) end,
    }
end

Buttons = {}
UIUtil = {
    CreateButtonStd = function(parent, style, text, size)
        local button = {
            label = { text = text, SetText = function(self, value) self.text = value end },
        }
        table.insert(Buttons, button)
        return button
    end,
}
LayoutHelpers = {
    FillParent = function(...) end,
    SetDimensions = function(...) end,
    AtLeftBottomIn = function(...) end,
    DepthOverParent = function(...) end,
}
WorldViewManager = { IsInputLocked = function() return false end }
CommandMeshResources = { Guard = { "guard-mesh", "guard-texture" } }

import = function(path)
    if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then return prototype end
    if path == "/lua/maui/dragger.lua" then return { Dragger = Dragger } end
    if path == "/lua/maui/group.lua" then return { Group = makeGroup } end
    if path == "/lua/ui/uiutil.lua" then return UIUtil end
    if path == "/lua/maui/layouthelpers.lua" then return LayoutHelpers end
    if path == "/lua/ui/game/shapes/LineShape.lua" then return { LineShape = function() return {} end } end
    if path == "/lua/ui/controls/worldmesh.lua" then return { WorldMesh = function() return {} end } end
    if path == "/lua/ui/game/commandmeshes.lua" then return { commandMeshResources = CommandMeshResources } end
    if path == "/lua/ui/game/worldview.lua" then return WorldViewManager end
    if path == "/lua/ui/game/gamemain.lua" then
        return { gameUIHidden = false, IsNISMode = function() return false end }
    end
    if path == "/lua/ui/game/commandmode.lua" then
        return { InCommandMode = function() return false end }
    end
    error("unexpected import: " .. tostring(path))
end

GetFrame = function() return { GetTopmostDepth = function() return 0 end } end
SessionGetScenarioInfo = function() return { size = { 100, 100 } } end
UnProject = function(worldView, screenPosition)
    return { screenPosition[1], 0, screenPosition[2] }
end
PostDragger = function(rootFrame, button, dragger) activeDragger = dragger end
selectedUnits = { { Army = 1, Kind = "engineer" } }
GetSelectedUnits = function() return selectedUnits end
callbackCalls = {}
SimCallback = function(data, addUnitSelection)
    table.insert(callbackCalls, { Data = data, AddUnitSelection = addUnitSelection })
end
LOG = function(message) end
WARN = function(message) end
"""


class StaffingUiTests(unittest.TestCase):
    def test_staff_button_routes_world_click_and_selection_to_sim(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        prototype = lua.execute(
            UI_SOURCE
            + "\nreturn { CreateButtons = CreateButtons, "
            + "HandleWorldViewEvent = HandleWorldViewEvent, "
            + "ShouldConsumeWorldEvent = ShouldConsumeWorldEvent }"
        )
        lua.globals().prototype = prototype
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_12", location = "/mock-mod" },
            }
            baseWorldViewCalls = 0
            stockWorldView = {
                HandleEvent = function(self, event)
                    baseWorldViewCalls = baseWorldViewCalls + 1
                    return true
                end,
            }
            WorldView = stockWorldView
        """)
        lua.execute(WORLDVIEW_HOOK_SOURCE)
        lua.execute(r"""
            prototype.CreateButtons({})
            assert(table.getn(Buttons) == 3)

            -- The first created control is the new Staff button.
            Buttons[1].OnClick()
            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })
            local event = {
                Type = "ButtonPress",
                Modifiers = { Left = true },
                MouseX = 15,
                MouseY = 15,
            }

            -- Active-mode input is handled before FAF's stock selection/orders.
            assert(WorldView.HandleEvent(worldView, event) == true)
            assert(baseWorldViewCalls == 0)
            assert(activeDragger ~= nil)

            -- Releasing the click must request the engine-attached selection:
            -- FAF's second SimCallback argument is the boolean
            -- addUnitSelection flag, never the unit table itself.
            activeDragger:OnRelease()
            assert(table.getn(callbackCalls) == 1)
            assert(callbackCalls[1].Data.Func == "FafBaseDomainsE3Staff")
            assert(callbackCalls[1].Data.Args.Position[1] == 15)
            assert(callbackCalls[1].Data.Args.Position[3] == 15)
            assert(callbackCalls[1].AddUnitSelection == true)

            -- With Staff mode disabled, the stock world view receives the click.
            Buttons[1].OnClick()
            assert(WorldView.HandleEvent(worldView, event) == true)
            assert(baseWorldViewCalls == 1)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
