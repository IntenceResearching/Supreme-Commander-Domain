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
Groups = {}
local function makeGroup()
    local group = {
        Depth = { Set = function(self, value) end },
        DisableHitTest = function(self) end,
        Destroy = function(self) self.destroyed = true end,
        Hide = function(self) self.hidden = true end,
        Show = function(self) self.hidden = false end,
    }
    table.insert(Groups, group)
    return group
end

Buttons = {}
Texts = {}
UIUtil = {
    bodyFont = "body",
    CreateText = function(parent, text, size, font, shadow)
        local row = {
            parent = parent, text = text,
            Destroy = function(self) self.destroyed = true end,
            DisableHitTest = function(self) self.hitTestDisabled = true end,
        }
        table.insert(Texts, row)
        return row
    end,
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
    AtLeftBottomIn = function(control, parent, x, y) control.x = x; control.y = y end,
    DepthOverParent = function(...) end,
}
WorldViewManager = { IsInputLocked = function() return false end, GetWorldViews = function() return {} end }
CommandMeshResources = { Guard = { "guard-mesh", "guard-texture" } }

import = function(path)
    if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then return prototype end
    if path == "/lua/maui/dragger.lua" then return { Dragger = Dragger } end
    if path == "/lua/maui/group.lua" then return { Group = makeGroup } end
    if path == "/lua/ui/uiutil.lua" then return UIUtil end
    if path == "/lua/maui/layouthelpers.lua" then return LayoutHelpers end
    if path == "/lua/ui/game/shapes/LineShape.lua" then return { LineShape = function() return {} end } end
    if path == "/lua/ui/controls/worldmesh.lua" then return { WorldMesh = function()
        return {
            SetMesh = function() end, SetLifetimeParameter = function() end,
            SetStance = function() end, SetHidden = function() end, Destroy = function() end,
        }
    end } end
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

GetFocusArmy = function() return 1 end
GetArmiesTable = function() return { armiesTable = {} } end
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


    def test_jobs_snapshot_panel_tracks_owned_domains_and_overlay_lifecycle(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        prototype = lua.execute(
            UI_SOURCE
            + "\nreturn { CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            + "SetOverlayHidden = SetOverlayHidden, OnUIDestroyed = OnUIDestroyed }"
        )
        lua.globals().prototype = prototype
        lua.execute(r"""
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            local function upsert(id, owner)
                return { Action = "upsert", Domain = { Id = id, Owner = owner, Polygon = polygon } }
            end
            local snapshot = {
                Action = "jobs",
                Metrics = { Assigned = 14, Completed = 9, Escalations = 2, BudgetHits = 3 },
                Domains = {
                    ["1"] = { Id = 1, JobWorkers = 4, Jobs = {
                        { Kind = "repair" }, { Kind = "repair", Anchor = true },
                        { Kind = "rebuild" }, { Kind = "assist" },
                    } },
                    ["2"] = { Id = 2, JobWorkers = 6, Jobs = { { Kind = "assist" } } },
                    ["3"] = { Id = 3, JobWorkers = 0, Jobs = {} },
                    ["4"] = { Id = 4, JobWorkers = 1, Jobs = {} },
                },
            }

            -- Sync may precede UI creation; owner information can appear later
            -- in the same batch. Foreign and unknown owners must be excluded.
            prototype.ProcessSync({ snapshot, upsert(3, 1), upsert(2, 2), upsert(1, 1) })
            assert(table.getn(Texts) == 0)
            prototype.CreateButtons({})
            assert(table.getn(Texts) == 3)
            assert(Texts[1].text == "Jobs global: Assigned 14  Completed 9  Escalations 2  BudgetHits 3  ExtRepair 0  Rejects 0")
            assert(Texts[2].text == "Domain 1: repair 2  rebuild 1  assist 1  workers 4/6  anchor yes")
            assert(Texts[3].text == "Domain 3: repair 0  rebuild 0  assist 0  workers 0/6  anchor no")
            assert(Texts[1].hitTestDisabled and Texts[2].hitTestDisabled)
            assert(Texts[1].x == 80 and Texts[1].y > Texts[2].y)
            assert(table.getn(callbackCalls) == 0)

            prototype.SetOverlayHidden(true)
            assert(Groups[1].hidden)
            prototype.SetOverlayHidden(false)
            assert(not Groups[1].hidden)

            -- Staff/upsert/remove events alone do not refresh the jobs panel.
            prototype.ProcessSync({ { Action = "staff", Id = 1, Count = 2 },
                { Action = "remove", Id = 3 } })
            assert(table.getn(Texts) == 3 and not Texts[2].destroyed)

            -- A later full snapshot replaces old rows, including deleted domains.
            -- If several snapshots arrive together, the last one wins.
            prototype.ProcessSync({ snapshot, {
                Action = "jobs", Metrics = { Assigned = 15 },
                Domains = { ["1"] = { Id = 1, JobWorkers = 0, Jobs = {} } },
            } })
            assert(Texts[1].destroyed and Texts[2].destroyed and Texts[3].destroyed)
            assert(table.getn(Texts) == 5)
            assert(Texts[4].text == "Jobs global: Assigned 15  Completed 0  Escalations 0  BudgetHits 0  ExtRepair 0  Rejects 0")
            assert(Texts[5].text == "Domain 1: repair 0  rebuild 0  assist 0  workers 0/6  anchor no")

            -- Recreating the UI restores the last snapshot; destruction clears it.
            prototype.CreateButtons({})
            assert(Groups[1].destroyed and table.getn(Texts) == 7)
            assert(Texts[7].text == Texts[5].text)
            -- Dynamic drought cap renders live on the HUD (e.g. 9/11):
            prototype.ProcessSync({ {
                Action = "jobs", Metrics = { Assigned = 20 },
                Domains = { ["1"] = { Id = 1, JobWorkers = 9, JobWorkerCap = 11, Jobs = {} } },
            } })
            assert(Texts[table.getn(Texts)].text == "Domain 1: repair 0  rebuild 0  assist 0  workers 9/11  anchor no")
            prototype.OnUIDestroyed()
            prototype.CreateButtons({})
            assert(table.getn(Texts) == 9)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
