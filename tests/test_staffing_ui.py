"""Lupa Lua 5.1 integration mock for the E3 Staff UI-to-Sim callback path and
for the v19 domain panel (window, rows, collapse, overlay lifecycle)."""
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
        Width = { Set = function(self, value) self.value = value end },
        Height = { Set = function(self, value) self.value = value end },
        Bottom = { Set = function(self, value) self.value = value end },
        DisableHitTest = function(self) self.hitTestDisabled = true end,
        Destroy = function(self) self.destroyed = true end,
        Hide = function(self) self.hidden = true end,
        Show = function(self) self.hidden = false end,
    }
    table.insert(Groups, group)
    return group
end

Buttons = {}
Texts = {}
Windows = {}
Shapes = {}
Meshes = {}
storedPreferences = {}
GetPreference = function(key)
    if storedPreferences == false then
        error("preferences are unavailable")
    end
    return storedPreferences[key]
end
SetPreference = function(key, value)
    if storedPreferences == false then
        error("preferences are unavailable")
    end
    storedPreferences[key] = value
end

local function makeWindow(parent, title, icon, pin, config, lockSize, lockPosition, prefID, left, top, bottom, right)
    local window = makeGroup()
    window.Kind = "window"
    window.Title = title
    window.PreferenceId = prefID
    window.Pinned = pin
    window.Configurable = config
    window.Left = left
    window.Right = right
    local geometry = { top = top, bottom = bottom }
    window.Top = function(self) return geometry.top end
    window.Height = function(self) return geometry.bottom - geometry.top end
    window.Bottom = {
        Set = function(self, value) geometry.bottom = value end,
        Get = function(self) return geometry.bottom end,
    }
    window.SetWindowAlpha = function(self, alpha) self.windowAlpha = alpha end
    window.SetMinimumResize = function(self, width, height)
        self.minimumResize = { width, height }
    end
    window.SetPositionLock = function(self, locked) self.positionLocked = locked end
    window.ClientGroup = makeGroup()
    window.ClientGroup.Width = function() return 316 end
    window.ClientGroup.Height = function() return 300 end
    window.OnClose = false
    window.OnPinCheck = false
    window.OnConfigClick = false
    table.insert(Windows, window)
    return window
end

UIUtil = {
    bodyFont = "body",
    fontColor = "font",
    titleFont = "title",
    CreateText = function(parent, text, size, font, shadow)
        local row = {
            parent = parent, text = text, size = size,
            visible = true,
            Destroy = function(self) self.destroyed = true end,
            DisableHitTest = function(self) self.hitTestDisabled = true end,
            SetText = function(self, value) self.text = value end,
            SetColor = function(self, value) self.color = value end,
            Show = function(self) self.visible = true end,
            Hide = function(self) self.visible = false end,
        }
        table.insert(Texts, row)
        return row
    end,
    CreateButtonStd = function(parent, style, text, size)
        local button = {
            Style = style,
            visible = true,
            label = { text = text, SetText = function(self, value) self.text = value end },
            Show = function(self) self.visible = true end,
            Hide = function(self) self.visible = false end,
        }
        table.insert(Buttons, button)
        return button
    end,
    CreateWindowStd = makeWindow,
}
LayoutHelpers = {
    FillParent = function(...) end,
    SetDimensions = function(control, width, height)
        control.width = width
        control.height = height
    end,
    AtLeftBottomIn = function(control, parent, x, y) control.x = x; control.y = y end,
    AtLeftTopIn = function(control, parent, x, y) control.x = x; control.y = y end,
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
    if path == "/lua/ui/game/shapes/LineShape.lua" then return { LineShape = function(worldView, from, to, size, color, thickness)
        local shape = {
            From = from, To = to, Color = color, Thickness = thickness,
            hidden = false,
            SetHidden = function(self, value) self.hidden = value end,
            Hide = function(self) self.hidden = true end,
            Show = function(self) self.hidden = false end,
            Destroy = function(self) self.destroyed = true end,
        }
        table.insert(Shapes, shape)
        return shape
    end } end
    if path == "/lua/ui/controls/worldmesh.lua" then return { WorldMesh = function()
        local mesh = {
            hidden = false,
            SetMesh = function() end, SetLifetimeParameter = function() end,
            SetStance = function() end,
            SetHidden = function(self, value) self.hidden = value end,
            Hide = function(self) self.hidden = true end,
            Show = function(self) self.hidden = false end,
            Destroy = function() end,
        }
        table.insert(Meshes, mesh)
        return mesh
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
callbackCalls = {}
SimCallback = function(data, addUnitSelection)
    table.insert(callbackCalls, { Data = data, AddUnitSelection = addUnitSelection })
end
LOG = function(message) end
WARN = function(message) table.insert(warnings, message) end
warnings = {}
"""


class StaffingUiTests(unittest.TestCase):
    def runtime(self, exported, prelude=""):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        if prelude:
            lua.execute(prelude)
        prototype = lua.execute(UI_SOURCE + "\nreturn { " + exported + " }")
        lua.globals().prototype = prototype
        return lua

    def test_panel_buttons_route_draw_and_delete_modes(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, "
            "HandleWorldViewEvent = HandleWorldViewEvent, "
            "ShouldConsumeWorldEvent = ShouldConsumeWorldEvent"
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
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
            -- v20 dropped the manual Staff button; v21 adds the three-state
            -- view button next to Draw and Delete.
            assert(table.getn(Buttons) == 3)
            assert(Buttons[1].label.text == "Draw")
            assert(Buttons[2].label.text == "Delete")
            assert(Buttons[3].label.text == "View: all")

            local window = Windows[1]
            assert(window.Title == "Supreme Commander Domains")
            assert(window.PreferenceId == "supreme_commander_domain_panel")
            assert(window.windowAlpha == 0.82)
            assert(window.Pinned == true)
            assert(window.minimumResize[1] == 330)
            assert(Buttons[1].width == 100 and Buttons[1].height == 26)
            assert(Buttons[1].x == 8 and Buttons[2].x == 114)
            assert(Buttons[3].x == 220)

            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })
            local press = {
                Type = "ButtonPress",
                Modifiers = { Left = true },
                MouseX = 15,
                MouseY = 15,
            }

            -- Draw mode consumes the click before FAF's stock selection/orders
            -- and submits the dragged rectangle to the Sim callback.
            Buttons[1].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 0)
            assert(activeDragger ~= nil)
            activeDragger:OnRelease(30, 30)
            assert(table.getn(callbackCalls) == 1)
            assert(callbackCalls[1].Data.Func == "FafBaseDomainsE2Create")
            assert(table.getn(callbackCalls[1].Data.Args.Polygon) == 4)
            -- Draw is a one-shot mode: it clears itself after the drag.
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 1)

            -- Delete mode routes a plain click to the removal callback.
            Buttons[2].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 1)
            activeDragger:OnRelease()
            assert(table.getn(callbackCalls) == 2)
            assert(callbackCalls[2].Data.Func == "FafBaseDomainsE2Remove")
            assert(callbackCalls[2].Data.Args.Position[1] == 15)
            assert(callbackCalls[2].Data.Args.Position[3] == 15)

            -- Toggling the mode off hands the click back to the stock view.
            Buttons[2].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 2)
        """)

    def test_view_button_cycles_all_none_and_cursor_modes(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            local polygonA = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            local polygonB = { {40,0,40}, {50,0,40}, {50,0,50}, {40,0,50} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygonA, StaffCount = 3 } },
                { Action = "upsert", Domain = { Id = 2, Owner = 1, Polygon = polygonB, StaffCount = 0 } },
            })

            -- 4 border edges per domain and one world view.
            assert(table.getn(Shapes) == 8)
            assert(table.getn(Meshes) == 2)
            for _, shape in pairs(Shapes) do
                assert(shape.hidden == false, "the default mode draws everything")
            end

            prototype.CreateButtons({})
            local viewButton = Buttons[3]
            assert(viewButton.label.text == "View: all")

            -- all -> none: borders and beacons disappear, the panel does not.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: none")
            for _, shape in pairs(Shapes) do assert(shape.hidden == true) end
            assert(Meshes[1].hidden == true and Meshes[2].hidden == true)
            assert(storedPreferences["supreme_commander_domain_view"] == "none")

            -- none -> cursor: still nothing until the mouse moves over a domain.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: cursor")
            for _, shape in pairs(Shapes) do assert(shape.hidden == true) end

            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })

            -- The mock UnProject maps screen (x, y) to world (x, 0, y).
            local handled = prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 15, MouseY = 15,
            })
            assert(handled == false, "hover mode must never consume input")
            local visible = 0
            for _, shape in pairs(Shapes) do
                if not shape.hidden then visible = visible + 1 end
            end
            assert(visible == 4, "only the hovered domain is drawn")
            assert(Meshes[1].hidden == false and Meshes[2].hidden == true)

            -- Outside every domain: nothing is shown.
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 30, MouseY = 30,
            })
            for _, shape in pairs(Shapes) do assert(shape.hidden == true) end

            -- Moving into the second domain flips the visible one.
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 45, MouseY = 45,
            })
            visible = 0
            for _, shape in pairs(Shapes) do
                if not shape.hidden then visible = visible + 1 end
            end
            assert(visible == 4)
            assert(Meshes[1].hidden == true and Meshes[2].hidden == false)

            -- cursor -> all.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: all")
            for _, shape in pairs(Shapes) do assert(shape.hidden == false) end
            assert(storedPreferences["supreme_commander_domain_view"] == "all")

            -- A domain created while a filtered mode is active must respect it.
            viewButton.OnClick()   -- none
            viewButton.OnClick()   -- cursor
            local polygonC = { {70,0,70}, {80,0,70}, {80,0,80}, {70,0,80} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 3, Owner = 1, Polygon = polygonC, StaffCount = 0 } },
            })
            for index = 9, 12 do
                assert(Shapes[index].hidden == true,
                    "a new domain does not flash in while cursor mode is active")
            end
        """)

    def test_view_mode_preference_is_stored_and_restored(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude='storedPreferences["supreme_commander_domain_view"] = "none"'
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            assert(Buttons[3].label.text == "View: none")
        """)

    def test_missing_preference_api_falls_back_to_showing_everything(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude="storedPreferences = false"
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            assert(Buttons[3].label.text == "View: all")
            -- Clicking must cycle even when the preference store is unavailable.
            Buttons[3].OnClick()
            assert(Buttons[3].label.text == "View: none")
            Buttons[3].OnClick()
            assert(Buttons[3].label.text == "View: cursor")
            Buttons[3].OnClick()
            assert(Buttons[3].label.text == "View: all")
        """)

    def test_domain_panel_lists_every_domain_and_keeps_its_state(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "SetOverlayHidden = SetOverlayHidden, OnUIDestroyed = OnUIDestroyed"
        )
        lua.execute(r"""
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            local function upsert(id, owner, staff)
                return { Action = "upsert", Domain = {
                    Id = id, Owner = owner, Polygon = polygon, StaffCount = staff } }
            end
            local snapshot = {
                Action = "jobs",
                Metrics = { Assigned = 14, Completed = 9, Escalations = 2, BudgetHits = 3 },
                Domains = {
                    ["1"] = { Id = 1, JobWorkers = 4, JobWorkerCap = 6, UnrebuiltStructures = 7, Jobs = {
                        { Kind = "repair" }, { Kind = "repair", Anchor = true },
                        { Kind = "rebuild" }, { Kind = "assist" },
                    } },
                    ["2"] = { Id = 2, JobWorkers = 6, JobWorkerCap = 6, Jobs = { { Kind = "assist" } } },
                    ["3"] = { Id = 3, JobWorkers = 0, JobWorkerCap = 5, Jobs = {} },
                    ["4"] = { Id = 4, JobWorkers = 1, JobWorkerCap = 9, Jobs = {} },
                },
            }

            -- Sync precedes UI creation and carries owner information later in
            -- the same batch. Domain 4 has no upsert yet, so its owner is
            -- unknown: it must still be listed instead of silently dropped, and
            -- foreign owners must be excluded.
            prototype.ProcessSync({ snapshot, upsert(3, 1, 0), upsert(2, 2, 4), upsert(1, 1, 3) })
            assert(table.getn(Texts) == 0, "no panel before CreateButtons")

            prototype.CreateButtons({})
            local window = Windows[1]
            assert(table.getn(Texts) == 5)

            -- Summary counts only the domains of the focused army (1, 3, 4).
            assert(Texts[1].text == "3 domains | 3 eng | rep 2 reb 1 | unbuilt 7")
            assert(Texts[2].text == "jobs 14 | done 9 | rejects 0 | errors 0")
            assert(Texts[2].color == "ffb9b9b9")
            assert(Texts[1].hitTestDisabled and Texts[2].hitTestDisabled)

            -- One row per listed domain, including the jobless ones (v18
            -- dropped exactly those) and the not-yet-known-owner domain.
            assert(Texts[3].text == "#1  eng 3  rep 2  reb 1  unbuilt 7  wrk 4/6")
            assert(Texts[3].color == "ffffd479")
            assert(Texts[4].text == "#3  eng 0  rep 0  reb 0  unbuilt 0  wrk 0/5")
            assert(Texts[4].color == "ffb9b9b9")
            assert(Texts[5].text == "#4  eng 0  rep 0  reb 0  unbuilt 0  wrk 1/9")
            assert(Texts[5].visible)

            -- A domain with no staff but unbuilt structures is the alarm case
            -- the player must be able to see at a glance.
            prototype.ProcessSync({ {
                Action = "jobs", Metrics = { Assigned = 15 },
                Domains = { ["1"] = { Id = 1, JobWorkers = 0, JobWorkerCap = 6,
                    UnrebuiltStructures = 2, Jobs = {} } },
            } })
            assert(Texts[3].text == "#1  eng 3  rep 0  reb 0  unbuilt 2  wrk 0/6")
            prototype.ProcessSync({ { Action = "staff", Id = 1, Count = 0 } })
            assert(Texts[3].text == "#1  eng 0  rep 0  reb 0  unbuilt 2  wrk 0/6")
            assert(Texts[3].color == "ffff8a7a")

            -- Rows are pooled: no new Text objects for the same domain count.
            assert(table.getn(Texts) == 5)

            -- Staff and remove events now refresh the list, and a removed
            -- domain leaves no row behind.
            prototype.ProcessSync({ { Action = "staff", Id = 3, Count = 2 } })
            assert(Texts[4].text == "#3  eng 2  rep 0  reb 0  unbuilt 0  wrk 0/5")
            prototype.ProcessSync({ { Action = "remove", Id = 3 } })
            assert(Texts[4].text == "#4  eng 0  rep 0  reb 0  unbuilt 0  wrk 1/9")
            assert(not Texts[5].visible)

            -- The window close button collapses the list instead of destroying
            -- the panel: the buttons and totals stay reachable.
            -- (Groups[1] is the window, [2] its client group, [3] the row list.)
            local rowsGroup = Groups[3]
            local top = window.Top()
            window.OnClose()
            assert(rowsGroup.hidden == true)
            assert(window.Bottom.Get() == top + 96)
            window.OnClose()
            assert(rowsGroup.hidden == false)
            assert(window.Bottom.Get() == top + 340)

            prototype.SetOverlayHidden(true)
            assert(window.hidden)
            prototype.SetOverlayHidden(false)
            assert(not window.hidden)

            prototype.OnUIDestroyed()
            assert(window.destroyed)
            prototype.CreateButtons({})
            assert(table.getn(Windows) == 2)
            -- A fresh panel starts empty: OnUIDestroyed clears the sync state.
            assert(Texts[table.getn(Texts)].text == "no domains yet - press Draw, then drag two corners")
        """)

    def test_panel_pin_locks_the_position_and_missing_window_api_is_survivable(self):
        lua = self.runtime("CreateButtons = CreateButtons")
        lua.execute(r"""
            prototype.CreateButtons({})
            local window = Windows[1]
            window.OnPinCheck(window, true)
            assert(window.positionLocked == true)
            window.OnPinCheck(window, false)
            assert(window.positionLocked == false)

            -- Older/newer UI builds without CreateWindowStd must not break the
            -- rest of the mod UI.
            UIUtil.CreateWindowStd = nil
            prototype.CreateButtons({})
            assert(table.getn(warnings) == 1)
            assert(string.find(warnings[1], "no window API", 1, true) ~= nil)
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
