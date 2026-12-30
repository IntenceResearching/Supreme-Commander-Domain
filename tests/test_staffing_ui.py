"""Lupa Lua 5.1 integration mock for the E3 Staff UI-to-Sim callback path and
for the v19 domain panel (window, rows, collapse, overlay lifecycle)."""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
UI_SOURCE = (ROOT / "lua/ui/game/domain_visual_prototype.lua").read_text()
LOCALE_SOURCE = (ROOT / "lua/ui/game/domain_locale.lua").read_text()
WORLDVIEW_HOOK_SOURCE = (ROOT / "hook/lua/ui/controls/worldview.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end

-- One test chunk holds dozens of asserts, so the plain "assertion failed" tells
-- nothing about which one broke. This wrapper adds the source line.
do
    local rawAssert = assert
    function assert(value, message)
        if not value then
            local line = nil
            if type(debug) == "table" and type(debug.getinfo) == "function" then
                local info = debug.getinfo(2, "l")
                line = info and info.currentline or nil
            end
            error(string.format("assertion failed at line %s: %s",
                tostring(line), tostring(message)), 2)
        end
        return value
    end
end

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

-- FA's controls expose Width/Height/Left/... as callable LazyVars: reading
-- them runs the bound function. The mock keeps that shape, because the panel
-- sizes its row list from PanelRowsGroup.Height().
local function makeLazyVar(initial)
    local var = { value = initial }
    var.Set = function(self, value)
        if type(value) == "function" then
            self.compute = value
        else
            self.compute = nil
            self.value = value
        end
    end
    var.Get = function(self) return self:GetValue() end
    var.GetValue = function(self)
        if self.compute ~= nil then
            return self.compute()
        end
        return self.value
    end
    return setmetatable(var, {
        __call = function(self) return self:GetValue() end,
    })
end

Bitmaps = {}
local function makeBitmap(parent)
    local bitmap = {
        parent = parent,
        Depth = { Set = function(self, value) end },
        Left = makeLazyVar(0),
        Top = makeLazyVar(0),
        Right = makeLazyVar(0),
        Bottom = makeLazyVar(0),
        Width = makeLazyVar(0),
        Height = makeLazyVar(0),
        DisableHitTest = function(self) self.hitTestDisabled = true end,
        SetSolidColor = function(self, color) self.color = color end,
        SetAlpha = function(self, alpha) self.alpha = alpha end,
        SetTexture = function(self, texture) self.texture = texture end,
        Show = function(self) self.hidden = false end,
        Hide = function(self) self.hidden = true end,
        Destroy = function(self) self.destroyed = true end,
        hidden = true,
    }
    table.insert(Bitmaps, bitmap)
    return bitmap
end

Groups = {}
local function makeGroup(parent)
    local group = {
        parent = parent,
        Depth = { Set = function(self, value) end },
        Left = makeLazyVar(0),
        Top = makeLazyVar(0),
        Right = makeLazyVar(0),
        Width = makeLazyVar(0),
        Height = makeLazyVar(0),
        Bottom = makeLazyVar(0),
        DisableHitTest = function(self) self.hitTestDisabled = true end,
        EnableHitTest = function(self) self.hitTestDisabled = false end,
        SetNeedsFrameUpdate = function(self, value) self.needsFrameUpdate = value end,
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

--- Puts the cursor on a control for `seconds`, the way MAUI would: a MouseEnter
--- event, then the frame driver ticks the hover timer.
function HoverFor(control, seconds)
    if type(control.HandleEvent) ~= "function" then
        return false
    end
    control.HandleEvent(control, { Type = "MouseEnter" })
    local elapsed = 0
    while elapsed < seconds do
        prototype.AnimateVisuals(0.25)
        elapsed = elapsed + 0.25
    end
    return true
end

function LeaveControl(control)
    if type(control.HandleEvent) == "function" then
        control.HandleEvent(control, { Type = "MouseExit" })
    end
end

--- Rows of the domain list: everything parented to the rows group. Button
--- labels and the header lines are Text controls too, so no test indexes Texts
--- blindly.
function RowTexts()
    -- Rows belong to the current panel: a rebuilt UI makes a new rows group and
    -- the old Text controls must not show up in a test.
    local group = nil
    for _, candidate in pairs(Groups) do
        if candidate.IsPanelRows then
            group = candidate
        end
    end

    local rows = {}
    if group then
        for _, text in pairs(Texts) do
            if text.parent == group then
                table.insert(rows, text)
            end
        end
    end
    return rows
end
--- v61: the list scrollbar is a Bitmap with the dim panel colour, parented to the
--- client group. Tests reach it the same way the player sees it: by colour.
function ScrollThumb()
    local window = Windows[table.getn(Windows)]
    if not window then
        return nil
    end
    for _, bitmap in pairs(Bitmaps) do
        if bitmap.color == "ffb9b9b9" and bitmap.parent == window.ClientGroup then
            return bitmap
        end
    end
    return nil
end

--- Rows that are painted right now (the pool keeps created controls, v61 hides the
--- ones outside the viewport instead of destroying them).
function VisibleRows()
    local shown = {}
    local rows = RowTexts()
    for index = 1, table.getn(rows) do
        if rows[index].visible then
            table.insert(shown, rows[index])
        end
    end
    return shown
end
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
    -- FA exposes Left as a callable LazyVar, like every other geometry field.
    window.Left = makeLazyVar(left)
    local geometry = { top = top, bottom = bottom, right = right }
    window.Right = {
        Set = function(self, value) geometry.right = value end,
        Get = function(self) return geometry.right end,
    }
    window.Width = function(self) return geometry.right - left end
    window.SetTitle = function(self, value) self.Title = value end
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
    -- The client area follows the window frame, so folding the panel (which
    -- shrinks the window) narrows the list exactly as it does in the game. The
    -- insets are the engine's own (lua/maui/window.lua): 5 px side borders, a
    -- 30 px title group and an 8 px bottom border - 10 px of width and 38 px of
    -- height that no mod gets to use.
    window.ClientGroup.Width = function() return window.Width() - 10 end
    window.ClientGroup.Height = function() return window.Height() - 38 end
    window.OnClose = false
    window.OnPinCheck = false
    window.OnConfigClick = false
    table.insert(Windows, window)
    return window
end

UIUtil = {
    bodyFont = "body",
    buttonFont = "button",
    fontColor = "font",
    titleFont = "title",
    CreateText = function(parent, text, size, font, shadow)
        -- FA's Text measures its own string (TextAdvance) and can clip itself to
        -- Right-Left (SetClipToWidth). The panel sizes every label from that, so
        -- the mock reproduces both instead of returning a stub.
        local row = {
            parent = parent, text = text or "", size = size, font = font,
            visible = true,
            clipToWidth = false,
            Left = makeLazyVar(0),
            Top = makeLazyVar(0),
            Right = makeLazyVar(0),
            Bottom = makeLazyVar(0),
            Destroy = function(self) self.destroyed = true end,
            DisableHitTest = function(self) self.hitTestDisabled = true end,
            EnableHitTest = function(self) self.hitTestDisabled = false end,
            SetText = function(self, value) self.text = value end,
            SetColor = function(self, value) self.color = value end,
            SetFont = function(self, family, pointSize) self.font = family; self.size = pointSize end,
            SetClipToWidth = function(self, value) self.clipToWidth = value and true or false end,
            TextAdvance = function(self)
                -- Same shape as the UI estimate: Cyrillic glyphs are two bytes
                -- but one glyph and slightly wider than Latin ones.
                local width = 0
                local text = self.text or ""
                for index = 1, string.len(text) do
                    local byte = string.byte(text, index)
                    if byte < 128 then
                        width = width + self.size * 0.52
                    elseif byte >= 192 then
                        width = width + self.size * 0.62
                    end
                end
                return math.floor(width)
            end,
            Show = function(self) self.visible = true end,
            Hide = function(self) self.visible = false end,
        }
        table.insert(Texts, row)
        return row
    end,
    CreateButtonStd = function(parent, style, text, size)
        -- Stock FAF buttons are four-texture controls (Button.__init in
        -- lua/maui/button.lua); the panel switches a button to its own active
        -- face for the "mode is on" state (v51), so the mock carries the same
        -- four faces and the same ApplyTextures path.
        local button = {
            Style = style,
            visible = true,
            mNormal = style .. "-up",
            mActive = style .. "-down",
            mHighlight = style .. "-over",
            mDisabled = style .. "-dis",
            SetTexture = function(self, texture) self.texture = texture end,
            SetNewTextures = function(self, normal, active, highlight, disabled)
                self.mNormal = normal
                self.mActive = active
                self.mHighlight = highlight
                self.mDisabled = disabled
            end,
            ApplyTextures = function(self)
                self.texture = self.mNormal
            end,
            Show = function(self) self.visible = true end,
            Hide = function(self) self.visible = false end,
            EnableHitTest = function(self) self.hitTestDisabled = false end,
            DisableHitTest = function(self) self.hitTestDisabled = true end,
            -- MAUI buttons consume the event; the hover help wraps this method.
            HandleEvent = function(self, event) return true end,
        }
        table.insert(Buttons, button)
        -- Stock FAF buttons put a real Text control on the button face; the mock
        -- does the same, so measurement, shrinking and clipping are all testable.
        button.label = UIUtil.CreateText(button, text or "", size, "button", true)
        button.label:DisableHitTest()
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
    AtLeftTopIn = function(control, parent, x, y) control.x = x; control.y = y; control.centred = false end,
    AtCenterIn = function(control, parent, top, left) control.centred = true end,
    DepthOverParent = function(...) end,
    RightOf = function(control, parent, padding) control.rightOf = parent end,
    ScaleNumber = function(number) return number end,
}
-- v69: the cutscene gate reads these three switches; the tests flip them.
TestWorldPlaying = true
TestInputLocked = false
TestNISActive = false
WorldIsPlaying = function() return TestWorldPlaying == true end
WorldViewManager = { IsInputLocked = function() return TestInputLocked == true end, GetWorldViews = function() return {} end }
CommandMeshResources = { Guard = { "guard-mesh", "guard-texture" } }

import = function(path)
    if path == "/mock-mod/lua/ui/game/domain_visual_prototype.lua" then return prototype end
    -- v41: the panel loads its strings from a sibling module, exactly as in the
    -- game (the mod folder is found through __active_mods).
    if string.find(path, "/lua/ui/game/domain_locale.lua", 1, true) then
        if DomainLocaleModule == nil then
            error("the locale module was not prepared by the test")
        end
        return DomainLocaleModule
    end
    if path == "/lua/maui/dragger.lua" then return { Dragger = Dragger } end
    if path == "/lua/maui/group.lua" then return { Group = makeGroup } end
    if path == "/lua/maui/bitmap.lua" then return { Bitmap = makeBitmap } end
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
        return { gameUIHidden = false, IsNISMode = function() return TestNISActive == true end }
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
        # The real translation table, not a stub: the UI is tested with the same
        # strings the game ships. It is loaded after the prelude, because the
        # module reads the stored language preference once at load.
        lua.globals().DomainLocaleModule = lua.execute(LOCALE_SOURCE)
        prototype = lua.execute(UI_SOURCE + "\nreturn { " + exported + " }")
        lua.globals().prototype = prototype
        return lua

    def test_panel_buttons_route_draw_delete_and_staff_modes(self):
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
            -- v45: one vertical column of five buttons (draw, appoint engineers,
            -- delete, view, cold/hot) and the list to their right. The language
            -- button is gone: the panel speaks the language of the game.
            assert(table.getn(Buttons) == 6)
            assert(Buttons[1].label.text == "Create Domain")
            assert(Buttons[2].label.text == "Appoint Engineers")
            assert(Buttons[3].label.text == "Delete")
            assert(Buttons[4].label.text == "View: all")
            assert(Buttons[5].label.text == "Change Activity")

            local window = Windows[1]
            -- v41: the caption fits the folded button column (166 px of client
            -- width, 176 px of window since v60); the stock title
            -- bar cannot clip, so a long name would paint past the frame.
            assert(window.Title == "SC Domains")
            -- v26 default spot: under the resource bar, right of the unit card.
            -- v27 default: under the resource bar, right of the icon column.
            assert(window.PreferenceId == "supreme_commander_domain_panel_v3")
            assert(window.Left() == 200 and window.Top() == 124)
            -- v45: the panel opens expanded, so the totals and the list are on
            -- screen from the first second instead of one click later.
            assert(window.Width() == 600, "expanded width, got " .. tostring(window.Width()))
            assert(window.Height() == 340, "expanded height, got " .. tostring(window.Height()))
            -- v41: the stock frame itself is translucent and our own wash is
            -- semi-transparent, so the map stays visible under the panel.
            assert(window.windowAlpha == 0.6, "the window frame is translucent")
            local frameBitmap, fillBitmap, scrollThumb = nil, nil, nil
            local glowPlates = 0
            for _, bitmap in pairs(Bitmaps) do
                if bitmap.color == "66ffd479" then
                    glowPlates = glowPlates + 1
                elseif bitmap.color == "cc5e7c8c" then
                    frameBitmap = bitmap
                elseif bitmap.color == "730b0f12" then
                    fillBitmap = bitmap
                elseif bitmap.color == "ffb9b9b9" then
                    scrollThumb = bitmap      -- v61: the list scrollbar
                end
            end
            assert(frameBitmap ~= nil and fillBitmap ~= nil, "a frame and a fill")
            assert(frameBitmap.color == "cc5e7c8c")
            assert(fillBitmap.color == "730b0f12", "the fill is about 45% opaque")
            assert(fillBitmap.hitTestDisabled, "the backdrop never eats clicks")
            assert(scrollThumb ~= nil, "v61: the list has a scrollbar")
            assert(scrollThumb.hidden == true, "no thumb while the list fits")
            -- v45: no plate is painted over a button any more. The v41 plate
            -- stayed on the two buttons that never went through the glow code.
            assert(glowPlates == 0, "no glow plate over a button")
            -- v35: the wheel goes through the stock window hook (FAF delivers it
            -- as WheelRotation), so only the window itself changes.
            assert(type(window.OnMouseWheel) == "function", "the list must catch the wheel")
            -- v45 opens expanded: the list is there without a click.
            assert(Groups[3].hidden == false)
            assert(window.Pinned == true)
            -- Folded, the panel is exactly the button column: six buttons (v69).
            assert(window.minimumResize[1] == 176)
            assert(window.minimumResize[2] == 242)
            assert(Buttons[1].width == 150 and Buttons[1].height == 26)
            -- Vertical column: one x for all six, and one row each.
            for index = 1, 6 do
                assert(Buttons[index].x == 8, "buttons share one column")
                assert(Buttons[index].y == 8 + (index - 1) * 32, "and stack downwards")
            end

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
            Buttons[3].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 1)
            activeDragger:OnRelease()
            assert(table.getn(callbackCalls) == 2)
            assert(callbackCalls[2].Data.Func == "FafBaseDomainsE2Remove")
            assert(callbackCalls[2].Data.Args.Position[1] == 15)
            assert(callbackCalls[2].Data.Args.Position[3] == 15)

            -- Toggling the mode off hands the click back to the stock view.
            Buttons[3].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 2)

            -- v32/v41: the Appoint Engineers button asks the engine to attach
            -- the current selection and sends the click position, so Sim can
            -- assign the selected engineers to the domain under the cursor.
            -- A mode button keeps its label; the mode itself is the state.
            Buttons[2].OnClick()
            assert(Buttons[2].label.text == "Appoint Engineers")
            assert(Buttons[2].Glow == nil, "v45: no glow plate on any button")
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 2)
            assert(table.getn(callbackCalls) == 3)
            assert(callbackCalls[3].Data.Func == "FafBaseDomainsE3Staff")
            assert(callbackCalls[3].Data.Args.Position[1] == 15)
            assert(callbackCalls[3].Data.Args.Position[3] == 15)
            assert(callbackCalls[3].AddUnitSelection == true,
                "the engine must attach the current selection")

            -- Staff mode is a toggle and stays on for repeated assignments.
            Buttons[2].OnClick()
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 3)

            -- v33: Change Activity asks Sim to flip the domain under the click
            -- between cold and hot; the border repaints from the sync upsert.
            Buttons[5].OnClick()
            assert(Buttons[5].Glow == nil)
            assert(WorldView.HandleEvent(worldView, press) == true)
            assert(baseWorldViewCalls == 3)
            assert(table.getn(callbackCalls) == 4)
            assert(callbackCalls[4].Data.Func == "FafBaseDomainsE4Activity")
            assert(callbackCalls[4].Data.Args.Position[1] == 15)
            assert(callbackCalls[4].Data.Args.Position[3] == 15)
        """)

    def test_the_button_of_the_mode_that_is_on_stays_lit(self):
        """v51: the mode that is waiting for a click is visible, not just a label."""
        lua = self.runtime("CreateButtons = CreateButtons")
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
            }
            prototype.CreateButtons({})
            assert(table.getn(Buttons) == 6)

            local function face(index)
                return tostring(Buttons[index].texture)
            end
            local UP = "/game/medium-btn/medium-up"
            local DOWN = "/game/medium-btn/medium-down"

            -- Nothing is on at start: every button shows its normal face.
            for index = 1, 5 do
                assert(face(index) == UP,
                    "button " .. index .. " starts unlit, got " .. face(index))
            end

            -- Draw is a one-shot mode, but while it waits for the drag its button
            -- is lit, and only that one.
            Buttons[1].OnClick()
            assert(face(1) == DOWN, "draw is lit, got " .. face(1))
            assert(face(2) == UP and face(3) == UP and face(5) == UP,
                "no other mode button is lit")

            -- Pressing another mode moves the light instead of stacking it.
            Buttons[2].OnClick()
            assert(face(1) == UP, "draw went off, got " .. face(1))
            assert(face(2) == DOWN, "appoint engineers is lit, got " .. face(2))

            -- The same button again turns the mode off.
            Buttons[2].OnClick()
            assert(face(2) == UP, "appoint engineers went off, got " .. face(2))

            -- Delete and Change Activity follow the same rule.
            Buttons[3].OnClick()
            assert(face(3) == DOWN, "delete is lit, got " .. face(3))
            Buttons[3].OnClick()
            assert(face(3) == UP, "delete went off, got " .. face(3))
            Buttons[5].OnClick()
            assert(face(5) == DOWN, "change activity is lit, got " .. face(5))
            Buttons[5].OnClick()
            assert(face(5) == UP, "change activity went off, got " .. face(5))

            -- The view button is not a mode: it is lit while the view is filtered
            -- at all, so "where did the borders go" answers itself.
            assert(face(4) == UP, "the all-view is not lit")
            Buttons[4].OnClick()
            assert(face(4) == DOWN, "a filtered view is lit, got " .. face(4))
            for _ = 1, 4 do
                Buttons[4].OnClick()
            end
            assert(Buttons[4].label.text == "View: all")
            assert(face(4) == UP, "back to all is unlit, got " .. face(4))

            -- v45 stays true: this is the button's own face, not a painted plate.
            for index = 1, 5 do
                assert(Buttons[index].Glow == nil, "no glow plate on button " .. index)
            end
        """)

    def test_view_button_cycles_all_none_and_cursor_modes(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            -- v22 decoration: 4 thin outline edges + 8 corner brackets + 4 edge
            -- ticks per domain (detail level "full" up to 12 domains); v64
            -- gives a hot zone 8 more: the travelling pulse bands.
            local perDomain = 24
            local function visibleCount()
                local visible = 0
                for _, shape in pairs(Shapes) do
                    if not shape.hidden then visible = visible + 1 end
                end
                return visible
            end
            local function allHidden(fromIndex, toIndex)
                for index = fromIndex, toIndex do
                    if not Shapes[index].hidden then return false end
                end
                return true
            end

            local polygonA = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            local polygonB = { {40,0,40}, {50,0,40}, {50,0,50}, {40,0,50} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 1, Owner = 1, Polygon = polygonA, StaffCount = 3 } },
                { Action = "upsert", Domain = { Active = true, Id = 2, Owner = 1, Polygon = polygonB, StaffCount = 0 } },
            })

            assert(table.getn(Shapes) == perDomain * 2)
            assert(table.getn(Meshes) == 2)
            assert(visibleCount() == perDomain * 2, "the default mode draws everything")

            prototype.CreateButtons({})
            local viewButton = Buttons[4]
            assert(viewButton.label.text == "View: all")

            -- all -> none: borders and beacons disappear, the panel does not.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: none")
            assert(visibleCount() == 0)
            assert(Meshes[1].hidden == true and Meshes[2].hidden == true)
            assert(storedPreferences["supreme_commander_domain_view"] == "none")

            -- none -> cursor: still nothing until the mouse moves over a domain.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: cursor")
            assert(visibleCount() == 0)

            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })

            -- The mock UnProject maps screen (x, y) to world (x, 0, y).
            local handled = prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 15, MouseY = 15,
            })
            assert(handled == false, "hover mode must never consume input")
            assert(visibleCount() == perDomain, "only the hovered domain is drawn")
            assert(allHidden(1, perDomain) == false)
            assert(allHidden(perDomain + 1, perDomain * 2) == true)
            assert(Meshes[1].hidden == false and Meshes[2].hidden == true)

            -- Outside every domain: nothing is shown.
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 30, MouseY = 30,
            })
            assert(visibleCount() == 0)

            -- Moving into the second domain flips the visible one.
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 45, MouseY = 45,
            })
            assert(visibleCount() == perDomain)
            assert(allHidden(1, perDomain) == true)
            assert(allHidden(perDomain + 1, perDomain * 2) == false)
            assert(Meshes[1].hidden == true and Meshes[2].hidden == false)

            -- cursor -> own: every own zone, the cursor no longer filters.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: own")
            assert(storedPreferences["supreme_commander_domain_view"] == "own")
            assert(visibleCount() == perDomain * 2,
                "both zones belong to the player, so own mode draws both")

            -- own -> own cursor: only the own zone under the mouse.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: own cursor")
            assert(storedPreferences["supreme_commander_domain_view"] == "ownHover")
            assert(visibleCount() == 0, "nothing is hovered yet")
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 12, MouseY = 12,
            })
            assert(visibleCount() == perDomain)
            assert(allHidden(1, perDomain) == false)
            assert(allHidden(perDomain + 1, perDomain * 2) == true)

            -- own cursor -> all.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: all")
            assert(visibleCount() == perDomain * 2)
            assert(storedPreferences["supreme_commander_domain_view"] == "all")

            -- A domain created while a filtered mode is active must respect it.
            viewButton.OnClick()   -- none
            viewButton.OnClick()   -- cursor
            local polygonC = { {70,0,70}, {80,0,70}, {80,0,80}, {70,0,80} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 3, Owner = 1, Polygon = polygonC, StaffCount = 0 } },
            })
            assert(allHidden(perDomain * 2 + 1, perDomain * 3) == true,
                "a new domain does not flash in while cursor mode is active")
        """)

    def test_domain_decoration_uses_thin_outlines_brackets_and_ticks(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent, AnimateVisuals = AnimateVisuals"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            -- A real army colour, so dim/bright shades are distinguishable.
            GetArmiesTable = function()
                return { armiesTable = { [1] = { color = "3f8fd6" } } }
            end
            local polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 1, Owner = 1, Polygon = polygon, StaffCount = 1 } },
            })

            -- Owner colour comes from the army table, which the mock leaves
            -- empty, so the fallback white/white-grey family is expected here.
            assert(table.getn(Shapes) == 24)

            -- Count the four thickness classes instead of relying on the exact
            -- emission order: 4 outline edges, 8 corner brackets, 4 edge ticks
            -- and, since v64, 8 travelling pulse bands (bracket x1.1).
            local counts = {}
            local bracketThickness = Shapes[5].Thickness
            local function classOf(thickness)
                if thickness <= 0.25 then return "outline" end
                if thickness < 0.45 then return "tick" end
                if thickness <= bracketThickness * 1.05 then return "bracket" end
                return "comet"
            end
            for _, shape in pairs(Shapes) do
                local class = classOf(shape.Thickness)
                counts[class] = (counts[class] or 0) + 1
            end
            assert(counts.outline == 4, "one thin line per edge")
            assert(counts.bracket == 8, "two thick corners per edge")
            assert(counts.tick == 4, "one small tick per edge")
            assert(counts.comet == 8, "two pulse bands per edge")

            -- Brackets are dimmed outlines plus bright brackets, not one colour.
            assert(Shapes[1].Color ~= Shapes[5].Color,
                "outline and brackets use different shades of the army colour")

            -- Hovering keeps the same shapes and only recolours them.
            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })
            local beforeOutline = Shapes[1].Color
            local beforeBracket = Shapes[5].Color
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 15, MouseY = 15,
            })
            assert(table.getn(Shapes) == 24, "hovering must not create new shapes")
            assert(Shapes[1].Color ~= beforeOutline, "outline brightens on hover")
            assert(Shapes[5].Color ~= beforeBracket, "brackets brighten on hover")

            -- v66: the pulse is a band born at the edge midpoint that runs out
            -- to the corner and dissolves into it, then is born again at the
            -- centre. The band swells as it runs and shrinks as it dissolves,
            -- so the centre is dark once it has passed. The outline and the
            -- brackets keep their thickness.
            prototype.CreateButtons({})
            local cometShape
            for _, shape in pairs(Shapes) do
                if shape.Thickness > bracketThickness * 1.05 then cometShape = shape end
            end
            assert(cometShape ~= nil, "a hot zone draws pulse bands")
            prototype.AnimateVisuals(0.05)
            prototype.AnimateVisuals(0.9)
            assert(cometShape.Position1 ~= nil, "the band is placed on the edge")

            local midpoints = {
                {15, 10}, {20, 15}, {15, 20}, {10, 15},
            }
            local function distToMidpoint(x, z)
                local best = 99
                for _, mid in pairs(midpoints) do
                    local d = math.sqrt((x - mid[1]) ^ 2 + (z - mid[2]) ^ 2)
                    if d < best then best = d end
                end
                return best
            end

            local outlineBeforePulse = Shapes[1].Thickness
            local bracketBeforePulse = Shapes[5].Thickness
            local minLen, maxLen = 99, 0
            local minTravel, maxTravel = 99, 0
            for step = 1, 48 do
                prototype.AnimateVisuals(0.37)
                local p1, p2 = cometShape.Position1, cometShape.Position2
                local len = math.sqrt((p1[1] - p2[1]) ^ 2 + (p1[3] - p2[3]) ^ 2)
                local cx, cz = (p1[1] + p2[1]) / 2, (p1[3] + p2[3]) / 2
                local travel = distToMidpoint(cx, cz)
                if len < minLen then minLen = len end
                if len > maxLen then maxLen = len end
                if travel < minTravel then minTravel = travel end
                if travel > maxTravel then maxTravel = travel end
            end
            -- The band is born at the centre (travel ~ 0) and runs out to the
            -- corner (travel ~ half the edge = 5), leaving the centre dark.
            assert(minTravel < 1, "the band is born at the edge centre")
            assert(maxTravel > 4, "the band runs out to the corner")
            -- It swells as it runs (a real length mid-run) and dissolves to a
            -- point at the corner: a short travelling band, not a long line.
            assert(maxLen > 1, "the band swells as it runs")
            assert(maxLen < 3, "the band is a short pulse, not a line to the corner")
            assert(minLen < 0.5, "the band dissolves to a point at the corner")
            assert(Shapes[1].Thickness == outlineBeforePulse, "outline does not pulse")
            assert(Shapes[5].Thickness == bracketBeforePulse, "brackets do not breathe")
        """)


    def test_only_a_hot_zone_has_the_assist_sign_and_the_heavy_frame(self):
        lua = self.runtime("ProcessSync = ProcessSync")
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            GetArmiesTable = function()
                return { armiesTable = { [1] = { color = "3f8fd6" } } }
            end
            local polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            local function upsert(active)
                prototype.ProcessSync({ { Action = "upsert", Domain = {
                    Id = 1, Owner = 1, Polygon = polygon, StaffCount = 0, Active = active } } })
            end
            upsert(false)
            assert(table.getn(Meshes) == 0, "a cold zone has no Assist sign")
            local cold = Shapes[1]
            upsert(true)
            assert(table.getn(Meshes) == 1, "a hot zone has one")
            local hot = Shapes[17]
            assert(hot.Thickness > 2 * cold.Thickness, "a hot frame is much heavier")
            assert(hot.Color ~= cold.Color)
        """)

    def test_staff_label_counts_helpers_and_turns_the_target_yellow(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "AnimateVisuals = AnimateVisuals"
        )
        lua.execute(r"""
            local view = {
                Project = function(self, position) return { x = 100, y = 50 } end,
                Left = function() return 0 end, Top = function() return 0 end,
                Width = function() return 800 end, Height = function() return 600 end,
            }
            WorldViewManager.GetWorldViews = function() return { Main = view } end
            prototype.CreateButtons({})
            local driven = false
            for _, group in pairs(Groups) do driven = driven or group.needsFrameUpdate == true end
            assert(driven, "without it the engine never calls OnFrame")

            local polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            local function upsert(active, staff)
                prototype.ProcessSync({ { Action = "upsert", Domain = { Id = 1, Owner = 1,
                    Polygon = polygon, StaffCount = staff, StaffTarget = 3, Active = active } } })
                prototype.AnimateVisuals(0.1)
            end
            local function label()
                local count, target
                for _, text in pairs(Texts) do
                    if text.font == "Arial Bold" then
                        if string.find(text.text, "/", 1, true) then count = text
                        elseif text.text ~= "" then target = text end
                    end
                end
                return count, target
            end
            local function helpers(n)
                prototype.ProcessSync({ { Action = "jobs",
                    Domains = { ["1"] = { Id = 1, Helpers = n, Jobs = {} } } } })
                prototype.AnimateVisuals(0.1)
            end

            upsert(false, 0)
            local coldCount, coldTarget = label()
            assert(coldCount ~= nil, "the numbers are always visible, cold zone included")
            assert(coldCount.text == "0/" and coldTarget.text == "3",
                "an empty cold zone still shows its numbers")
            upsert(true, 3)
            local count, target = label()
            assert(count.text == "3/" and target.text == "3")
            assert(target.color == "ffffffff")
            assert(count.parent.hidden == false and count.size == 18)
            helpers(4)
            assert(count.text == "7/" and target.text == "3", count.text)
            assert(target.color == "ffffdc00", "helpers turn the target yellow")
            helpers(0)
            assert(count.text == "3/" and target.color == "ffffffff")
        """)

    def test_cold_domain_is_drawn_whiter_than_the_owner_colour(self):
        lua = self.runtime("ProcessSync = ProcessSync")
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            GetArmiesTable = function()
                return { armiesTable = { [1] = { color = "3f8fd6" } } }
            end
            local polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }

            -- Every upsert recreates the decoration, so read the bracket of the
            -- newest batch: 4 outlines first, then the first bracket. The batch
            -- size differs (a hot one also carries 8 pulse bands), so remember
            -- where it starts instead of counting backwards.
            local batchStart = 0
            local function bracketColor()
                return Shapes[batchStart + 5].Color
            end
            local function parse(hex)
                return tonumber(string.sub(hex, 1, 2), 16),
                    tonumber(string.sub(hex, 3, 4), 16),
                    tonumber(string.sub(hex, 5, 6), 16)
            end

            -- Hot (the default publish for an active domain): the owner colour
            -- itself draws the brackets, so the border reads "mine".
            batchStart = table.getn(Shapes)
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 0, Active = true } },
            })
            local hotR, hotG, hotB = parse(bracketColor())

            -- Cold: same hue, washed towards white - "this zone only waits".
            batchStart = table.getn(Shapes)
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 0, Active = false } },
            })
            local coldHex = bracketColor()
            local coldR, coldG, coldB = parse(coldHex)

            assert(coldHex ~= "3f8fd6", "a cold border must not use the raw owner colour")
            assert(coldR > hotR and coldG > hotG and coldB > hotB,
                "a cold border must be lighter on every channel, got " .. tostring(coldHex))
            assert(coldHex ~= "ffffff", "washed towards white, not bleached")

            -- Switching back restores the exact owner colour.
            batchStart = table.getn(Shapes)
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 0, Active = true } },
            })
            assert(bracketColor() == "3f8fd6", "a hot border returns to the owner colour")
        """)

    def test_decoration_detail_falls_back_for_many_domains(self):
        lua = self.runtime("ProcessSync = ProcessSync")
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            local function addDomain(index)
                local x = 2 + (index - 1) * 3
                local y = 2 + math.mod(index - 1, 20) * 3
                prototype.ProcessSync({
                    { Action = "upsert", Domain = { Id = index, Owner = 1, StaffCount = 0,
                        Polygon = { {x,y,x}, {x+2,y,x}, {x+2,y,x+2}, {x,y,x+2} } } },
                })
            end

            -- Up to 12 domains: full decoration, 16 shapes each.
            for index = 1, 12 do addDomain(index) end
            assert(table.getn(Shapes) == 12 * 16)

            -- 13..40: brackets only, 12 shapes each.
            local before = table.getn(Shapes)
            addDomain(13)
            assert(table.getn(Shapes) - before == 12,
                "past the full-detail limit the ticks are dropped")

            -- Past 40 domains: plain outlines, 4 shapes each.
            for index = 14, 41 do addDomain(index) end
            before = table.getn(Shapes)
            addDomain(42)
            assert(table.getn(Shapes) - before == 4,
                "many domains fall back to the cheap outline only")
        """)

    def test_view_mode_preference_is_stored_and_restored(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude='storedPreferences["supreme_commander_domain_view"] = "none"'
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            assert(Buttons[4].label.text == "View: none")
        """)

    def test_missing_preference_api_falls_back_to_showing_everything(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude="storedPreferences = false"
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            assert(Buttons[4].label.text == "View: all")
            -- Clicking must cycle even when the preference store is unavailable.
            Buttons[4].OnClick()
            assert(Buttons[4].label.text == "View: none")
            Buttons[4].OnClick()
            assert(Buttons[4].label.text == "View: cursor")
            Buttons[4].OnClick()
            assert(Buttons[4].label.text == "View: own")
            Buttons[4].OnClick()
            assert(Buttons[4].label.text == "View: own cursor")
            Buttons[4].OnClick()
            assert(Buttons[4].label.text == "View: all")
        """)

    def test_hostile_domains_are_never_drawn_and_follow_the_controlled_side(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent, AnimateVisuals = AnimateVisuals"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            enemyArmies = { [2] = true }
            IsEnemy = function(army, focus) return enemyArmies[army] == true end

            local function visibleIn(fromIndex, toIndex)
                for index = fromIndex, toIndex do
                    if not Shapes[index].hidden then return true end
                end
                return false
            end

            local polygonA = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            local polygonB = { {40,0,40}, {50,0,40}, {50,0,50}, {40,0,50} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 1, Owner = 1, Polygon = polygonA, StaffCount = 2 } },
                { Action = "upsert", Domain = { Active = true, Id = 2, Owner = 2, Polygon = polygonB, StaffCount = 0 } },
            })

            assert(table.getn(Shapes) == 48)
            assert(visibleIn(1, 24) == true, "the player's own domain is drawn")
            assert(visibleIn(25, 48) == false, "an enemy domain is not drawn at all")
            assert(Meshes[2].hidden == true, "and its beacon stays hidden")

            -- The cursor cannot reveal it either.
            prototype.CreateButtons({})
            local viewButton = Buttons[4]
            viewButton.OnClick()   -- none
            viewButton.OnClick()   -- cursor
            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 45, MouseY = 45,
            })
            assert(visibleIn(1, 48) == false,
                "hovering an enemy domain must not reveal it")

            -- Sides swap (campaign cheat): the filter follows without new sync.
            enemyArmies = { [1] = true }
            GetFocusArmy = function() return 2 end
            prototype.AnimateVisuals(0.1)
            viewButton.OnClick()   -- all
            assert(visibleIn(25, 48) == true, "the new side's own domain is drawn")
            assert(visibleIn(1, 24) == false, "the former side's domain is now hidden")
        """)

    def test_allied_domains_stay_visible_and_unknown_relations_are_hidden(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            enemyArmies = { [3] = true }
            IsEnemy = function(army, focus) return enemyArmies[army] == true end

            local function visibleIn(fromIndex, toIndex)
                for index = fromIndex, toIndex do
                    if not Shapes[index].hidden then return true end
                end
                return false
            end

            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, StaffCount = 1,
                    Polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} } } },
                { Action = "upsert", Domain = { Id = 2, Owner = 2, StaffCount = 0,
                    Polygon = { {30,0,30}, {40,0,30}, {40,0,40}, {30,0,40} } } },
                { Action = "upsert", Domain = { Id = 3, Owner = 3, StaffCount = 0,
                    Polygon = { {50,0,50}, {60,0,50}, {60,0,60}, {50,0,60} } } },
            })

            prototype.CreateButtons({})
            assert(visibleIn(1, 16) == true, "own domain")
            assert(visibleIn(17, 32) == true, "an ally on the same side is visible")
            assert(visibleIn(33, 48) == false, "an enemy domain is hidden")
        """)

    def test_ally_domains_behave_exactly_like_own_ones_in_every_view_mode(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            enemyArmies = { [3] = true }
            IsEnemy = function(army, focus) return enemyArmies[army] == true end
            GetArmiesTable = function()
                return { armiesTable = {
                    [1] = { color = "3f8fd6", team = 1 },
                    [2] = { color = "d6a13f", team = 1 },
                    [3] = { color = "d63f3f", team = 2 },
                } }
            end

            local function visibleIn(fromIndex, toIndex)
                local count = 0
                for index = fromIndex, toIndex do
                    if not Shapes[index].hidden then count = count + 1 end
                end
                return count
            end

            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 1, Owner = 1, StaffCount = 1,
                    Polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} } } },
                { Action = "upsert", Domain = { Active = true, Id = 2, Owner = 2, StaffCount = 0,
                    Polygon = { {40,0,40}, {60,0,40}, {60,0,60}, {40,0,60} } } },
                { Action = "upsert", Domain = { Active = true, Id = 3, Owner = 3, StaffCount = 0,
                    Polygon = { {70,0,70}, {90,0,70}, {90,0,90}, {70,0,90} } } },
            })
            prototype.CreateButtons({})
            local viewButton = Buttons[4]

            -- all: own + ally drawn, enemy not.
            assert(visibleIn(1, 24) == 24)
            assert(visibleIn(25, 48) == 24, "an ally zone is drawn like an own one")
            assert(visibleIn(49, 72) == 0)
            assert(Shapes[25].Color ~= Shapes[1].Color,
                "an ally keeps its own army colour, not the player's")

            -- none: the ally zone disappears too.
            viewButton.OnClick()
            assert(visibleIn(1, 24) == 0 and visibleIn(25, 48) == 0)

            -- cursor: hovering the ally zone shows it, own one hides.
            viewButton.OnClick()
            local worldView = setmetatable({
                GetRootFrame = function() return {} end,
            }, { __index = WorldView })
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 50, MouseY = 50,
            })
            assert(visibleIn(1, 24) == 0)
            assert(visibleIn(25, 48) == 24, "cursor mode reveals an ally zone")
            assert(visibleIn(49, 72) == 0, "and still never an enemy one")

            -- own: the ally zone is filtered out, an own one stays.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: own")
            assert(visibleIn(1, 24) == 24)
            assert(visibleIn(25, 48) == 0, "own mode hides an allied zone")
            assert(visibleIn(49, 72) == 0)

            -- own cursor: hovering the ally zone does not reveal it.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: own cursor")
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 50, MouseY = 50,
            })
            assert(visibleIn(1, 24) == 0, "the cursor is over the ally zone, not an own one")
            assert(visibleIn(25, 48) == 0, "own cursor never reveals an ally zone")
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 15, MouseY = 15,
            })
            assert(visibleIn(1, 24) == 24, "own cursor shows the own zone under the mouse")
            assert(visibleIn(25, 48) == 0)

            -- back to all; the ally zone highlights like an own one.
            viewButton.OnClick()
            assert(viewButton.label.text == "View: all")
            assert(visibleIn(25, 48) == 24)
            local allyOutlineBefore = Shapes[25].Color
            local allyBracketBefore = Shapes[29].Color
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 15, MouseY = 15,
            })
            assert(Shapes[25].Color == allyOutlineBefore,
                "moving onto an own zone resets the ally highlight")
            prototype.HandleWorldViewEvent(worldView, {
                Type = "MouseMotion", MouseX = 50, MouseY = 50,
            })
            assert(Shapes[25].Color ~= allyOutlineBefore, "ally outline brightens on hover")
            assert(Shapes[29].Color ~= allyBracketBefore, "ally brackets brighten on hover")

            -- The ally beacon is shown exactly like the own one.
            assert(Meshes[1].hidden == false and Meshes[2].hidden == false)
            assert(Meshes[3].hidden == true)
        """)

    def test_observers_see_every_domain(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync",
            prelude="GetFocusArmy = function() return -1 end"
        )
        lua.execute(r"""
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            IsEnemy = function(army, focus) return true end

            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, StaffCount = 0,
                    Polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} } } },
                { Action = "upsert", Domain = { Id = 2, Owner = 2, StaffCount = 0,
                    Polygon = { {30,0,30}, {40,0,30}, {40,0,40}, {30,0,40} } } },
            })
            prototype.CreateButtons({})

            local visible = 0
            for _, shape in pairs(Shapes) do
                if not shape.hidden then visible = visible + 1 end
            end
            assert(visible == 32, "an observer keeps the full picture")
        """)

    def test_ui_runs_under_faf_strict_globals(self):
        """Any global read that was never declared must raise, as it does in FA.

        game_28256372: `CreateVisual` read `detail` one statement before its
        `local` line. Lupa (Lua 5.1) silently hands back nil, so every mock test
        stayed green while FA raised "access to nonexistent global variable
        detail" and drew nothing at all. This test installs FA's behaviour.
        """
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "SetOverlayHidden = SetOverlayHidden"
        )
        lua.execute(r"""
            setmetatable(_G, {
                __index = function(self, key)
                    error('access to nonexistent global variable "' .. tostring(key) .. '"')
                end,
            })

            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            prototype.ProcessSync({ { Action = "upsert", Domain = {
                Id = 1, Owner = 1, StaffCount = 0,
                Polygon = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} } } } })
            prototype.CreateButtons({})

            -- A visual really exists and carries the decoration detail level.
            local drawn = 0
            for _, shape in pairs(Shapes) do drawn = drawn + 1 end
            assert(drawn == 16, "full detail draws 16 lines per zone, got " .. tostring(drawn))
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
            assert(table.getn(RowTexts()) == 3, "three visible domains")

            -- Summary counts only the domains of the focused army (1, 3, 4).
            assert(Texts[1].text == "3 domains | 3 eng | rep 2 reb 1 | unbuilt 7")
            assert(Texts[2].text == "jobs 14 | done 9 | rejects 0 | errors 0")
            assert(Texts[2].color == "ffb9b9b9")
            -- v42: the header lines take the cursor for the hover help, but they
            -- never consume an event, so clicks still reach the panel.
            assert(Texts[1].hitTestDisabled == false and Texts[2].hitTestDisabled == false)
            assert(Texts[1].HandleEvent(Texts[1], { Type = "MouseMotion" }) == false)

            -- One row per listed domain, including the jobless ones (v18
            -- dropped exactly those) and the not-yet-known-owner domain.
            assert(RowTexts()[1].text == "#1  eng 3  rep 2  reb 1  unbuilt 7  wrk 4/6")
            assert(RowTexts()[1].color == "ffffd479")
            assert(RowTexts()[2].text == "#3  eng 0  rep 0  reb 0  unbuilt 0  wrk 0/5")
            assert(RowTexts()[2].color == "ffb9b9b9")
            assert(RowTexts()[3].text == "#4  eng 0  rep 0  reb 0  unbuilt 0  wrk 1/9")
            assert(RowTexts()[3].visible)

            -- A domain with no staff but unbuilt structures is the alarm case
            -- the player must be able to see at a glance.
            prototype.ProcessSync({ {
                Action = "jobs", Metrics = { Assigned = 15 },
                Domains = { ["1"] = { Id = 1, JobWorkers = 0, JobWorkerCap = 6,
                    UnrebuiltStructures = 2, Jobs = {} } },
            } })
            assert(RowTexts()[1].text == "#1  eng 3  rep 0  reb 0  unbuilt 2  wrk 0/6")
            prototype.ProcessSync({ { Action = "staff", Id = 1, Count = 0 } })
            assert(RowTexts()[1].text == "#1  eng 0  rep 0  reb 0  unbuilt 2  wrk 0/6")
            assert(RowTexts()[1].color == "ffff8a7a")

            -- Rows are pooled: no new Text objects for the same domain count.
            assert(table.getn(RowTexts()) == 3)

            -- Staff and remove events now refresh the list, and a removed
            -- domain leaves no row behind.
            prototype.ProcessSync({ { Action = "staff", Id = 3, Count = 2 } })
            assert(RowTexts()[2].text == "#3  eng 2  rep 0  reb 0  unbuilt 0  wrk 0/5")
            prototype.ProcessSync({ { Action = "remove", Id = 3 } })
            assert(RowTexts()[2].text == "#4  eng 0  rep 0  reb 0  unbuilt 0  wrk 1/9")
            assert(not RowTexts()[3].visible)

            -- The window close button collapses the list instead of destroying
            -- the panel: the buttons and totals stay reachable.
            -- (Groups[1] is the window, [2] its client group, [3] the row list.)
            -- v45 opens expanded, so the first click folds, the second expands.
            local rowsGroup = Groups[3]
            local top = window.Top()
            assert(rowsGroup.hidden == false)
            assert(window.Bottom.Get() == top + 340)
            -- Folded the panel is the five-button column plus the window chrome,
            -- 242 px tall with six buttons (v59: the Activity button used to hang past the frame).
            window.OnClose()
            assert(rowsGroup.hidden == true)
            assert(window.Bottom.Get() == top + 242)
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
            local freshRows = RowTexts()
            assert(freshRows[1].text == "no domains yet - press Create Domain, then drag two corners",
                "empty hint, got " .. tostring(freshRows[1].text))
        """)

    def test_the_list_never_grows_the_window(self):
        """v61: adding domains must not resize the panel by itself.

        v35 grew the window on every new domain ("панель растёт с каждой записью",
        image-16.png), and the growth also ignored whatever size the player had
        given the window, so the rows ended up outside the frame.
        """
        lua = self.runtime("CreateButtons = CreateButtons, ProcessSync = ProcessSync")
        lua.execute(r"""
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            local batch = {}
            for id = 1, 20 do
                table.insert(batch, { Action = "upsert", Domain = {
                    Id = id, Owner = 1, Polygon = polygon, StaffCount = 1 } })
            end
            local snapshot = { Action = "jobs", Metrics = { Assigned = 20 }, Domains = {} }
            for id = 1, 20 do
                snapshot.Domains[tostring(id)] = {
                    Id = id, JobWorkers = 1, JobWorkerCap = 6, Jobs = {} }
            end
            table.insert(batch, snapshot)
            prototype.ProcessSync(batch)

            prototype.CreateButtons({})
            local window = Windows[1]
            assert(window.Height() == 340 and window.Width() == 600,
                "the panel keeps the size it was given")

            -- The viewport: 340 px of window, 40 px of chrome, two header lines
            -- and the padding leave 254 px of rows, which is 16 rows of 15 px.
            assert(table.getn(RowTexts()) == 16, "rows painted: " .. tostring(table.getn(RowTexts())))
            assert(Texts[1].text == "20 domains | 20 eng | rep 0 reb 0 | unbuilt 0 | +4 below",
                "summary, got " .. tostring(Texts[1].text))
            assert(RowTexts()[1].text == "#1  eng 1  rep 0  reb 0  unbuilt 0  wrk 1/6")

            -- Forty more domains change the counters, not the window.
            for id = 21, 60 do
                prototype.ProcessSync({ { Action = "upsert", Domain = {
                    Id = id, Owner = 1, Polygon = polygon, StaffCount = 1 } } })
            end
            assert(window.Height() == 340, "the window never grows by itself, got "
                .. tostring(window.Height()))
            assert(table.getn(RowTexts()) == 16, "the viewport is fixed, got "
                .. tostring(table.getn(RowTexts())))
            assert(string.find(Texts[1].text, "+44 below", 1, true) ~= nil,
                "summary, got " .. tostring(Texts[1].text))
        """)

    def test_the_domain_list_scrolls_instead_of_growing(self):
        """v35/v61: a base with dozens of domains is a scrolling list.

        game_28259025 had fifteen domains: the panel painted only the rows the
        window fitted and offered no way to reach the rest. Since v61 the place
        for them is the wheel and the scrollbar, not a taller window.
        """
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "ScrollPanel = ScrollPanel, AnimateVisuals = AnimateVisuals, "
            "OnUIDestroyed = OnUIDestroyed"
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            local window = Windows[1]
            assert(Groups[3].hidden == false)

            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            local batch = {}
            for id = 1, 40 do
                table.insert(batch, { Action = "upsert", Domain = {
                    Id = id, Owner = 1, Polygon = polygon, StaffCount = 1 } })
            end
            local snapshot = { Action = "jobs", Metrics = { Assigned = 40 }, Domains = {} }
            for id = 1, 40 do
                snapshot.Domains[tostring(id)] = {
                    Id = id, JobWorkers = 0, JobWorkerCap = 6, Jobs = {} }
            end
            table.insert(batch, snapshot)
            prototype.ProcessSync(batch)

            assert(window.Height() == 340, "the window stays put, got " .. tostring(window.Height()))
            assert(Texts[1].text == "40 domains | 40 eng | rep 0 reb 0 | unbuilt 0 | +24 below",
                "summary, got " .. tostring(Texts[1].text))
            assert(RowTexts()[1].text == "#1  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")
            assert(RowTexts()[16].text == "#16  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")

            -- Scrolling by hand.
            assert(prototype.ScrollPanel(4) == true)
            assert(Texts[1].text == "40 domains | 40 eng | rep 0 reb 0 | unbuilt 0 | 4 above | +20 below",
                "scrolled summary, got " .. tostring(Texts[1].text))
            assert(RowTexts()[1].text == "#5  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")

            -- The mouse wheel moves the same list: FAF reports one notch as
            -- +/-120 and the stock window forwards it to OnMouseWheel.
            window.OnMouseWheel(window, 120)
            assert(RowTexts()[1].text == "#2  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6",
                "wheel up scrolls back, got " .. tostring(RowTexts()[1].text))
            window.OnMouseWheel(window, -120)
            assert(RowTexts()[1].text == "#5  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")
            window.OnMouseWheel(window, 600)    -- a fast flick is bounded
            assert(RowTexts()[1].text == "#1  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6",
                "one event scrolls at most four notches and stops at the top, got "
                    .. tostring(RowTexts()[1].text))
            assert(Texts[1].text == "40 domains | 40 eng | rep 0 reb 0 | unbuilt 0 | +24 below")
            window.OnMouseWheel(window, 0)      -- noise is ignored
            assert(RowTexts()[1].text == "#1  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")

            -- The ends clamp instead of scrolling into empty space.
            assert(prototype.ScrollPanel(1000) == true)
            assert(Texts[1].text == "40 domains | 40 eng | rep 0 reb 0 | unbuilt 0 | 24 above",
                "bottom summary, got " .. tostring(Texts[1].text))
            assert(RowTexts()[16].text == "#40  eng 1  rep 0  reb 0  unbuilt 0  wrk 0/6")
            assert(prototype.ScrollPanel(5) == false, "already at the bottom")

            -- A new domain keeps the end in view while the list is at the end.
            prototype.ProcessSync({ { Action = "upsert", Domain = {
                Id = 41, Owner = 1, Polygon = polygon, StaffCount = 1 } } })
            assert(string.sub(RowTexts()[16].text, 1, 3) == "#41",
                "the newest domain stays visible, got " .. tostring(RowTexts()[16].text))

            -- v61: the scrollbar thumb says where in the list the player is. The
            -- viewport is 254 px for 41 rows, so the thumb is 254 * 16 / 41 = 99
            -- px tall and sits at the bottom while the list is scrolled to the end.
            local thumb = ScrollThumb()
            assert(thumb ~= nil, "the list has a scrollbar")
            assert(thumb.hidden == false, "the thumb is shown while the list overflows")
            assert(thumb.Bottom() - thumb.Top() == 99,
                "thumb height, got " .. tostring(thumb.Bottom() - thumb.Top()))
            assert(thumb.Top() == 38 + (254 - 99),
                "the thumb reaches the bottom, got " .. tostring(thumb.Top()))

            -- Nothing to scroll, nothing to show.
            prototype.OnUIDestroyed()
            prototype.ProcessSync({ { Action = "upsert", Domain = {
                Id = 1, Owner = 1, Polygon = polygon, StaffCount = 1 } } })
            prototype.CreateButtons({})
            assert(ScrollThumb().hidden == true, "one row needs no scrollbar")
        """)

    def test_the_list_follows_a_manually_resized_window(self):
        """v61: the frame is the viewport, so dragging it shorter hides rows at once.

        image-17.png: 22 rows painted over a window body about 170 px tall. The
        row count was the one from the last sync - the stock window is resizable
        (CreateWindowStd is called with lockSize = false) and remembers its size,
        but the mod never listened to OnResize/OnResizeSet.
        """
        lua = self.runtime("CreateButtons = CreateButtons, ProcessSync = ProcessSync")
        lua.execute(r"""
            prototype.CreateButtons({})
            local window = Windows[1]
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            for id = 1, 40 do
                prototype.ProcessSync({ { Action = "upsert", Domain = {
                    Id = id, Owner = 1, Polygon = polygon, StaffCount = 1 } } })
            end
            assert(table.getn(VisibleRows()) == 16,
                "full viewport, got " .. tostring(table.getn(VisibleRows())))

            -- The player drags the bottom edge up: 10 rows of list left.
            window.Bottom:Set(window.Top() + 40 + 38 + 8 + 10 * 15)
            window.OnResizeSet(window)

            assert(table.getn(VisibleRows()) == 10,
                "the list follows the frame at once, got " .. tostring(table.getn(VisibleRows())))
            -- And every painted row really is inside the window: the rows area is
            -- 150 px of client height, so ten rows of 15 px fit and an eleventh
            -- would paint over the map.
            local rows = RowTexts()
            for index = 1, 10 do
                assert((index - 1) * 15 + 15 <= 150,
                    "row " .. index .. " would leave the frame")
                assert(rows[index].visible == true, "row " .. index .. " is painted")
            end
            assert(window.Width() == 600, "a vertical drag does not change the width")

            -- A taller window shows more rows, up to the row pool limit.
            window.Bottom:Set(window.Top() + 40 + 38 + 8 + 60 * 15)
            window.OnResize()
            assert(table.getn(VisibleRows()) == 32,
                "never more than PanelRowLimit rows, got " .. tostring(table.getn(VisibleRows())))

            -- Back to the size it opened with.
            window.Bottom:Set(window.Top() + 340)
            window.OnResizeSet(window)
            assert(table.getn(VisibleRows()) == 16,
                "back to 16 rows, got " .. tostring(table.getn(VisibleRows())))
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


    def test_every_button_label_fits_inside_its_button(self):
        """v41: a label may not paint outside the button that owns it."""
        lua = self.runtime("CreateButtons = CreateButtons")
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_41", location = "/mock-mod" },
            }
            prototype.CreateButtons({})

            local available = 150 - 10
            local function checkFit(label)
                assert(label:TextAdvance() <= available,
                    "label overflows its button: " .. tostring(label.text)
                        .. " (" .. tostring(label:TextAdvance()) .. " px)")
                assert(label.size >= 8 and label.size <= 11, "font stays readable")
            end

            for index = 1, 5 do
                checkFit(Buttons[index].label)
                assert(string.len(Buttons[index].label.text) > 1, "no empty label")
            end

            -- v45: the English "Create Domain (draw)" did not fit the 150 px
            -- button and painted past it, so the mode is no longer in the name.
            assert(Buttons[1].label.text == "Create Domain")
            assert(string.find(Buttons[1].label.text, "(draw)", 1, true) == nil)
        """)

    def test_a_russian_game_shows_every_label_in_russian(self):
        """v45: the panel speaks the game's language, with no switch to press."""
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync",
            prelude='__language = "ru"'
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_45", location = "/mock-mod" },
            }
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 2 } },
                { Action = "jobs", Metrics = { Assigned = 4, Completed = 3 }, Domains = {} },
            })
            prototype.CreateButtons({})

            assert(Buttons[1].label.text == "Создать домен")
            assert(Buttons[2].label.text == "Назначить инженеров")
            assert(Buttons[3].label.text == "Удалить")
            assert(Buttons[4].label.text == "Вид: все")
            assert(Buttons[5].label.text == "Активность")
            assert(Windows[1].Title == "Домены")
            -- Lua 5.0 strings are bytes, so Cyrillic is compared in full.
            assert(string.find(Texts[1].text, "доменов", 1, true) ~= nil,
                "summary, got " .. tostring(Texts[1].text))
            assert(Texts[2].text == "задач 4 | готово 3 | отказов 0 | ошибок 0",
                "jobs line, got " .. tostring(Texts[2].text))
            -- Nothing is written into the preferences any more: the game is the
            -- only source of the language.
            assert(storedPreferences["supreme_commander_domain_language"] == nil)
        """)

    def test_a_language_pinned_by_an_older_release_is_ignored(self):
        """v45: the language button is gone, so an old "ru" pin must not stick."""
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude='storedPreferences["supreme_commander_domain_language"] = "ru"\n'
                    '__language = "us"'
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_45", location = "/mock-mod" },
            }
            prototype.CreateButtons({})
            assert(Buttons[1].label.text == "Create Domain",
                "label, got " .. tostring(Buttons[1].label.text))
            assert(Buttons[4].label.text == "View: all",
                "label, got " .. tostring(Buttons[4].label.text))
            assert(Windows[1].Title == "SC Domains")
        """)

    def test_no_button_carries_a_glow_plate(self):
        """v45: the v41 plate could not be switched off and stayed on two buttons.

        It was an opaque-ish yellow rectangle painted over the button, so the
        View and Language buttons sat under a wash nobody could remove (the glow
        code only ever visited the four mode buttons). It is gone: nothing is
        painted over a button, and the label alone says what the button does.
        """
        lua = self.runtime(
            "CreateButtons = CreateButtons, HandleWorldViewEvent = HandleWorldViewEvent"
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_45", location = "/mock-mod" },
            }
            prototype.CreateButtons({})

            for index = 1, 5 do
                assert(Buttons[index].Glow == nil, "no glow plate on any button")
            end

            for _, bitmap in pairs(Bitmaps) do
                assert(bitmap.color ~= "66ffd479", "the glow colour is gone")
            end

            -- Switching a mode on changes nothing but the state: the label and
            -- the button face stay as they are.
            local before = Buttons[1].label.text
            Buttons[1].OnClick()
            assert(Buttons[1].label.text == before, "the label never changes")
            assert(Buttons[1].Glow == nil)
            Buttons[1].OnClick()
            assert(Buttons[1].Glow == nil)
        """)

    def test_rows_and_header_lines_are_truncated_and_never_overflow(self):
        """v41: text that does not fit is cut with "..." and clipped."""
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync"
        )
        lua.execute(r"""
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            local batch = {}
            for id = 1, 40 do
                table.insert(batch, { Action = "upsert", Domain = {
                    Id = id, Owner = 1, Polygon = polygon, StaffCount = 3 } })
            end
            local snapshot = { Action = "jobs", Metrics = { Assigned = 40 }, Domains = {} }
            for id = 1, 40 do
                snapshot.Domains[tostring(id)] = {
                    Id = id, JobWorkers = 2, JobWorkerCap = 6, Jobs = {} }
            end
            table.insert(batch, snapshot)
            prototype.ProcessSync(batch)

            prototype.CreateButtons({})
            -- v45: the panel opens expanded, so the list has its column already.

            local columnWidth = 600 - 10 - 166 - 10 - 8
            local function fits(textControl)
                assert(textControl.clipToWidth == true, "every line is clipped")
                assert(textControl:TextAdvance() <= textControl.Right() - textControl.Left(),
                    "painted " .. tostring(textControl:TextAdvance()) .. " px into "
                        .. tostring(textControl.Right() - textControl.Left()) .. " px")
            end

            fits(Texts[1])
            fits(Texts[2])
            assert(string.sub(Texts[1].text, -3) ~= "...", "the summary fits at 600 px")

            local rows = RowTexts()
            for index = 1, table.getn(rows) do
                fits(rows[index])
            end

            -- A deliberately narrow window truncates instead of overflowing:
            -- the player can drag the panel narrower than the list wants.
            Windows[1].Right:Set(Windows[1].Left() + 300)
            prototype.ProcessSync(batch)
            local narrow = RowTexts()[1]
            assert(string.sub(narrow.text, -3) == "...", "a narrow row ends with ...")
            assert(narrow:TextAdvance() <= narrow.Right() - narrow.Left(),
                "the truncated row fits its column")
            assert(string.sub(Texts[1].text, -3) == "...", "the summary truncates too")
            assert(columnWidth > 0)
        """)

    def test_folded_panel_is_the_button_column_and_restores_its_width(self):
        lua = self.runtime("CreateButtons = CreateButtons, TogglePanelCollapsed = TogglePanelCollapsed")
        lua.execute(r"""
            prototype.CreateButtons({})
            local window = Windows[1]

            -- v45 opens expanded: summary, jobs line and the list are all there.
            assert(window.Width() == 600, "expanded width, got " .. tostring(window.Width()))
            assert(Texts[1].visible == true and Texts[2].visible == true)
            assert(Groups[3].hidden == false)

            prototype.TogglePanelCollapsed()   -- fold
            assert(window.Width() == 176, "folded width, got " .. tostring(window.Width()))
            assert(Texts[1].visible == false, "the summary is hidden while folded")
            assert(Texts[2].visible == false, "the jobs line is hidden while folded")
            assert(Groups[3].hidden == true)

            prototype.TogglePanelCollapsed()   -- unfold again
            assert(window.Width() >= 486, "the list gets its column back")
            assert(Texts[1].visible == true and Texts[2].visible == true)
            assert(Groups[3].hidden == false)
        """)

    def test_folded_panel_keeps_every_button_inside_the_client_area(self):
        """v60: the window frame eats 10 px of width and 38 px of height before a
        mod gets an inch. The folded window is the button column plus that chrome,
        so all five buttons sit inside the client area with the panel padding on
        every side. The mock keeps the engine's own insets (lua/maui/window.lua),
        so dropping either chrome from the folded size fails here - v59 left the
        height out and the last button hung below the frame, v60 found the width.
        """
        lua = self.runtime("CreateButtons = CreateButtons, TogglePanelCollapsed = TogglePanelCollapsed")
        lua.execute(r"""
            local PADDING = 8        -- PanelLayout.Padding
            local BUTTON_WIDTH = 150
            local BUTTON_HEIGHT = 26
            local BUTTON_GAP = 6

            prototype.CreateButtons({})
            local window = Windows[1]
            prototype.TogglePanelCollapsed()   -- fold to the button column

            local client = window.ClientGroup
            local neededWidth = PADDING + BUTTON_WIDTH + PADDING
            local neededHeight = PADDING + 6 * BUTTON_HEIGHT + 5 * BUTTON_GAP + PADDING
            -- Width is exact: the column and the two paddings, nothing left over.
            assert(client.Width() == neededWidth,
                "folded client width, got " .. tostring(client.Width()))
            -- Height carries the 2 px of slack the chrome constant keeps on top
            -- of the frame's real 38 px, so the last button never touches it.
            assert(client.Height() >= neededHeight,
                "folded client height, got " .. tostring(client.Height()))
            assert(client.Height() <= neededHeight + 4,
                "the folded panel wastes height: " .. tostring(client.Height())
                    .. " vs " .. tostring(neededHeight))

            assert(table.getn(Buttons) == 6, "five buttons")
            for index = 1, table.getn(Buttons) do
                local button = Buttons[index]
                assert(button.x == PADDING, "button " .. index .. " keeps the left margin")
                assert(button.y == PADDING + (index - 1) * (BUTTON_HEIGHT + BUTTON_GAP),
                    "button " .. index .. " keeps its row")
                assert(button.x + button.width + PADDING <= client.Width(),
                    "button " .. index .. " runs past the client area on the right: "
                        .. tostring(button.x + button.width + PADDING) .. " > "
                        .. tostring(client.Width()))
                assert(button.y + button.height + PADDING <= client.Height(),
                    "button " .. index .. " runs past the client area at the bottom: "
                        .. tostring(button.y + button.height + PADDING) .. " > "
                        .. tostring(client.Height()))
            end
        """)


    def test_hovering_a_button_explains_it_after_a_short_rest(self):
        """v42: the bubble waits ~1.5 s and describes the control under it."""
        lua = self.runtime(
            "CreateButtons = CreateButtons, AnimateVisuals = AnimateVisuals, "
            "Tooltip = Tooltip"
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_42", location = "/mock-mod" },
            }
            prototype.CreateButtons({})

            local draw = Buttons[1]
            -- A quick pass over the button shows nothing.
            HoverFor(draw, 1.0)
            assert(prototype.Tooltip.Shown == false, "no bubble after one second")

            -- Resting on it opens the bubble.
            HoverFor(draw, 0.75)
            assert(prototype.Tooltip.Shown == true, "the bubble opens after 1.5 s")
            assert(prototype.Tooltip.Group.hidden == false)
            assert(prototype.Tooltip.Lines[1].text == "Create Domain",
                "title, got " .. tostring(prototype.Tooltip.Lines[1].text))
            local body = ""
            for index = 2, table.getn(prototype.Tooltip.Lines) do
                body = body .. " " .. tostring(prototype.Tooltip.Lines[index].text)
            end
            assert(string.find(body, "rectangle", 1, true) ~= nil,
                "the body explains the mode, got " .. body)

            -- The bubble sits beside the panel, not on top of it.
            local client = Windows[1].ClientGroup
            assert(prototype.Tooltip.Group.Left() >= client.Width(),
                "bubble x " .. tostring(prototype.Tooltip.Group.Left())
                    .. " must be right of the " .. tostring(client.Width()) .. " px panel")

            -- Leaving the button closes it.
            LeaveControl(draw)
            assert(prototype.Tooltip.Shown == false)
            assert(prototype.Tooltip.Group.hidden == true)

            -- Another button explains itself, in the same language.
            HoverFor(Buttons[2], 1.6)
            assert(prototype.Tooltip.Lines[1].text == "Appoint Engineers")

            -- The last button explains the cold/hot switch.
            LeaveControl(Buttons[2])
            HoverFor(Buttons[5], 1.6)
            assert(prototype.Tooltip.Lines[1].text == "Change Activity",
                "title, got " .. tostring(prototype.Tooltip.Lines[1].text))
            local activityBody = ""
            for index = 2, table.getn(prototype.Tooltip.Lines) do
                activityBody = activityBody .. " " .. tostring(prototype.Tooltip.Lines[index].text)
            end
            assert(string.find(activityBody, "cold", 1, true) ~= nil,
                "the body explains the switch, got " .. activityBody)
        """)

    def test_hovering_a_row_describes_that_zone(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "AnimateVisuals = AnimateVisuals, Tooltip = Tooltip"
        )
        lua.execute(r"""
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 3, Active = true } },
                { Action = "upsert", Domain = { Id = 2, Owner = 1, Polygon = polygon, StaffCount = 0 } },
                { Action = "jobs", Metrics = { Assigned = 5 }, Domains = {
                    ["1"] = { Id = 1, JobWorkers = 4, JobWorkerCap = 6, UnrebuiltStructures = 2, Jobs = {
                        { Kind = "repair" }, { Kind = "rebuild" }, { Kind = "repair" },
                    } },
                    ["2"] = { Id = 2, JobWorkers = 0, JobWorkerCap = 5, Jobs = {} },
                } },
            })
            prototype.CreateButtons({})
            -- v45: the list is visible from the start, no click needed.

            local rows = RowTexts()
            assert(table.getn(rows) == 2)

            -- Row 1: a hot zone with work in flight.
            HoverFor(rows[1], 1.6)
            assert(prototype.Tooltip.Shown == true)
            assert(prototype.Tooltip.Lines[1].text == "Zone #1",
                "title, got " .. tostring(prototype.Tooltip.Lines[1].text))
            local body = ""
            for index = 2, table.getn(prototype.Tooltip.Lines) do
                body = body .. " " .. tostring(prototype.Tooltip.Lines[index].text)
            end
            assert(string.find(body, "engineers 3", 1, true) ~= nil, "staff, got " .. body)
            assert(string.find(body, "workers 4/6", 1, true) ~= nil, "busy workers, got " .. body)
            assert(string.find(body, "Hot:", 1, true) ~= nil, "a hot zone says so")

            -- Row 2: nobody on staff, so the help says it out loud.
            LeaveControl(rows[1])
            HoverFor(rows[2], 1.6)
            assert(prototype.Tooltip.Lines[1].text == "Zone #2")
            local second = ""
            for index = 2, table.getn(prototype.Tooltip.Lines) do
                second = second .. " " .. tostring(prototype.Tooltip.Lines[index].text)
            end
            assert(string.find(second, "Cold:", 1, true) ~= nil, "cold note, got " .. second)
            assert(string.find(second, "No engineers", 1, true) ~= nil, "staff warning, got " .. second)
        """)

    def test_the_hover_bubble_never_hangs_around(self):
        lua = self.runtime(
            "CreateButtons = CreateButtons, SetOverlayHidden = SetOverlayHidden, "
            "TogglePanelCollapsed = TogglePanelCollapsed, AnimateVisuals = AnimateVisuals, "
            "Tooltip = Tooltip"
        )
        lua.execute(r"""
            prototype.CreateButtons({})
            -- v45 opens expanded, so the buttons are clickable right away.
            HoverFor(Buttons[1], 1.6)
            assert(prototype.Tooltip.Shown == true)

            -- Folding the panel must not leave a bubble floating over the map.
            prototype.TogglePanelCollapsed()
            assert(prototype.Tooltip.Shown == false)
            assert(prototype.Tooltip.Group.hidden == true)

            -- Nor must hiding the overlay.
            prototype.TogglePanelCollapsed()
            prototype.TogglePanelCollapsed()
            HoverFor(Buttons[1], 1.6)
            assert(prototype.Tooltip.Shown == true)
            prototype.SetOverlayHidden(true)
            assert(prototype.Tooltip.Shown == false)
            prototype.SetOverlayHidden(false)
        """)


    def test_the_panel_speaks_the_language_the_game_is_set_to(self):
        """v43/v45: a Russian game gets a Russian panel with nothing to press."""
        cases = (
            ("ru", "Создать домен", "1 доменов"),
            ("us", "Create Domain", "1 domains"),
            # Languages without a translation here fall back to English.
            ("de", "Create Domain", "1 domains"),
        )
        for game_language, first_button, summary in cases:
            lua = self.runtime(
                "CreateButtons = CreateButtons, ProcessSync = ProcessSync",
                prelude='__language = "{}"'.format(game_language)
            )
            lua.execute(r"""
                __active_mods = {
                    { uid = "supreme_commander_domain_45", location = "/mock-mod" },
                }
                local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
                prototype.ProcessSync({
                    { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 1 } },
                })
                prototype.CreateButtons({})
                assert(Buttons[1].label.text == "%s",
                    "button, got " .. tostring(Buttons[1].label.text))
                assert(string.find(Texts[1].text, "%s", 1, true) ~= nil,
                    "summary, got " .. tostring(Texts[1].text))
                -- Nothing is written: the game is the only source of the language.
                assert(storedPreferences["supreme_commander_domain_language"] == nil)
            """ % (first_button, summary))

    def test_the_panel_still_works_without_language_information(self):
        """No __language, no preference API: English, no crash."""
        for prelude in ('storedPreferences = false', '__language = nil'):
            lua = self.runtime("CreateButtons = CreateButtons", prelude=prelude)
            lua.execute(r"""
                __active_mods = {
                    { uid = "supreme_commander_domain_43", location = "/mock-mod" },
                }
                prototype.CreateButtons({})
                assert(Buttons[1].label.text == "Create Domain")
                assert(Buttons[4].label.text == "View: all")
                assert(Windows[1].Title == "SC Domains")
            """)

    def test_the_game_language_is_read_from_the_options_when_absent(self):
        """__language missing: the stored game option is used instead."""
        lua = self.runtime("CreateButtons = CreateButtons")
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_43", location = "/mock-mod" },
            }
            -- Only the client preference knows the game language here.
            storedPreferences["options_overrides.language"] = "ru"
            DomainLocaleModule.Initialise()
            prototype.CreateButtons({})
            assert(Buttons[1].label.text == "Создать домен",
                "button, got " .. tostring(Buttons[1].label.text))
            assert(Buttons[4].label.text == "Вид: все",
                "button, got " .. tostring(Buttons[4].label.text))
        """)


    def test_panel_survives_a_language_module_it_cannot_read(self):
        """game_28264531: FA handed back the global environment, not the module.

        Reading `.Text` off it raised `access to nonexistent global variable
        "Text"` inside the strict-globals config. That one line aborted the whole
        build - the window stayed a wide empty box with a single label-less
        button - and the same read crashed the game when the panel's X was
        pressed. The panel must come up English instead, and never raise.
        """
        broken_import = (
            "-- Exactly what FA does for a file it cannot run: the table has no\n"
            "-- fields of its own, and any read falls through to the strict global\n"
            "-- environment, which raises.\n"
            "brokenLocale = setmetatable({}, {\n"
            "    __index = function(self, key)\n"
            "        error('access to nonexistent global variable \"' .. tostring(key) .. '\"', 2)\n"
            "    end,\n"
            "})\n"
            "stockImport = import\n"
            "import = function(path)\n"
            "    if string.find(path, \"/lua/ui/game/domain_locale.lua\", 1, true) then\n"
            "        return brokenLocale\n"
            "    end\n"
            "    return stockImport(path)\n"
            "end\n"
        )
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync",
            prelude=broken_import
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_44", location = "/mods/faf-base-domains/" },
            }
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 2 } },
            })

            -- Nothing may escape: this is the call that used to raise.
            prototype.CreateButtons({})

            -- English defaults, and a full panel rather than one bare button.
            assert(table.getn(Buttons) == 6, "buttons, got " .. tostring(table.getn(Buttons)))
            assert(Buttons[1].label.text == "Create Domain")
            assert(Buttons[4].label.text == "View: all")
            assert(Buttons[5].label.text == "Change Activity")
            assert(Windows[1].Title == "SC Domains",
                "title, got " .. tostring(Windows[1].Title))
            assert(string.find(Texts[1].text, "domains", 1, true) ~= nil,
                "summary, got " .. tostring(Texts[1].text))

            -- Expanded, with the list and the totals, not a wide empty window.
            assert(Windows[1].Width() == 600, "width, got " .. tostring(Windows[1].Width()))
            assert(Windows[1].Height() == 340, "height, got " .. tostring(Windows[1].Height()))

            -- The X of the panel folds it down to the button column instead of
            -- raising into the engine.
            Windows[1].OnClose()
            assert(Windows[1].Width() == 176, "folded width, got " .. tostring(Windows[1].Width()))
            -- v59: folded height carries the window chrome, so the last button
            -- (Activity) sits inside the frame instead of hanging past it.
            assert(Windows[1].Height() == 242, "folded height, got " .. tostring(Windows[1].Height()))

            -- And the reason is in the log, once.
            local warned = 0
            for index = 1, table.getn(warnings) do
                if string.find(warnings[index], "language module was not found", 1, true) ~= nil then
                    warned = warned + 1
                end
            end
            assert(warned == 1, "one warning about the missing language module, got " .. tostring(warned))
        """)

    def test_a_broken_step_does_not_stop_the_rest_of_the_panel(self):
        """One failed builder must cost its own control, not the whole build."""
        broken_headers = (
            "-- Break only the header lines (they are the texts parented to the\n"
            "-- panel itself); button labels are parents of their own and keep\n"
            "-- working, exactly as in the game.\n"
            "stockCreateText = UIUtil.CreateText\n"
            "UIUtil.CreateText = function(parent, ...)\n"
            "    if type(parent) == \"table\" and parent.Style == nil then\n"
            "        error(\"header text is unavailable\")\n"
            "    end\n"
            "    return stockCreateText(parent, ...)\n"
            "end\n"
        )
        lua = self.runtime(
            "CreateButtons = CreateButtons",
            prelude=broken_headers
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_44", location = "/mock-mod" },
            }
            prototype.CreateButtons({})

            -- The headers are missing, the buttons and the collapse still work.
            assert(table.getn(Buttons) == 6, "buttons, got " .. tostring(table.getn(Buttons)))
            assert(Buttons[2].label.text == "Appoint Engineers")
            assert(Windows[1].Width() == 600, "width, got " .. tostring(Windows[1].Width()))
            assert(Windows[1].Height() == 340, "height, got " .. tostring(Windows[1].Height()))

            local warned = 0
            for index = 1, table.getn(warnings) do
                if string.find(warnings[index], "headers failed", 1, true) ~= nil then
                    warned = warned + 1
                end
            end
            assert(warned == 1, "the failed step is reported, got " .. tostring(warned))
        """)


    def test_panel_reads_the_language_from_the_module_environment(self):
        """FA's import hands back the module environment, not the returned table.

        The locale file publishes itself there as `DomainLocale`; that is the
        path the game takes. Without it a Russian game fell back to English, and
        an unguarded read of the missing field took the whole panel down.
        """
        env_import = (
            "-- FA style: the importer sees everything the file defined at top\n"
            "-- level, not the value its chunk returns.\n"
            "stockImport = import\n"
            "import = function(path)\n"
            "    if string.find(path, \"/lua/ui/game/domain_locale.lua\", 1, true) then\n"
            "        return { DomainLocale = DomainLocaleModule }\n"
            "    end\n"
            "    return stockImport(path)\n"
            "end\n"
        )
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync",
            prelude='__language = "ru"\n' + env_import
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_44", location = "/mods/faf-base-domains/" },
            }
            local polygon = { {0, 0, 0}, {10, 0, 0}, {10, 0, 10}, {0, 0, 10} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Id = 1, Owner = 1, Polygon = polygon, StaffCount = 1 } },
            })
            prototype.CreateButtons({})

            -- A Russian game gets the Russian panel through the environment.
            assert(Buttons[1].label.text == "Создать домен",
                "button, got " .. tostring(Buttons[1].label.text))
            assert(Buttons[4].label.text == "Вид: все",
                "button, got " .. tostring(Buttons[4].label.text))
            assert(Windows[1].Title == "Домены",
                "title, got " .. tostring(Windows[1].Title))
            assert(string.find(Texts[1].text, "доменов", 1, true) ~= nil,
                "summary, got " .. tostring(Texts[1].text))
        """)

    def test_panel_and_zones_disappear_during_cutscenes_and_loading(self):
        """v69: the panel and the zone borders exist only while the game is played.

        A non-interactive sequence, the start-of-match camera (input locked) and
        a world that is not running yet all hide everything and turn the mode
        buttons off, so nothing can be clicked in a cutscene."""
        lua = self.runtime(
            "CreateButtons = CreateButtons, ProcessSync = ProcessSync, "
            "HandleWorldViewEvent = HandleWorldViewEvent, ToggleCreateMode = ToggleCreateMode"
        )
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
            }
            WorldViewManager.GetWorldViews = function() return { Main = {} } end
            local polygonA = { {10,0,10}, {20,0,10}, {20,0,20}, {10,0,20} }
            prototype.ProcessSync({
                { Action = "upsert", Domain = { Active = true, Id = 1, Owner = 1, Polygon = polygonA, StaffCount = 3 } },
            })
            prototype.CreateButtons({})

            local function anyZoneVisible()
                for _, shape in pairs(Shapes) do
                    if not shape.hidden then return true end
                end
                return false
            end
            local function tick()
                for _, group in pairs(Groups) do
                    if group.OnFrame then group.OnFrame(group, 0.05) end
                end
            end
            local UP = "/game/medium-btn/medium-up"

            -- Gameplay: panel and zones are on.
            tick()
            assert(Windows[1].hidden ~= true, "panel shown in gameplay")
            assert(anyZoneVisible(), "zones shown in gameplay")

            -- Non-interactive sequence: everything goes.
            TestNISActive = true
            tick()
            assert(Windows[1].hidden == true, "panel hidden in a cutscene")
            assert(not anyZoneVisible(), "zones hidden in a cutscene")

            -- Clicks do nothing: the mode button cannot be lit.
            prototype.ToggleCreateMode()
            assert(Buttons[1].texture == UP, "draw cannot be armed in a cutscene")

            -- Back to gameplay: it all comes back.
            TestNISActive = false
            tick()
            assert(Windows[1].hidden ~= true, "panel back after the cutscene")
            assert(anyZoneVisible(), "zones back after the cutscene")

            -- Start-of-match camera: input is locked.
            TestInputLocked = true
            tick()
            assert(Windows[1].hidden == true, "panel hidden while input is locked")
            assert(not anyZoneVisible(), "zones hidden while input is locked")
            TestInputLocked = false

            -- The world has not started yet.
            TestWorldPlaying = false
            tick()
            assert(Windows[1].hidden == true, "panel hidden before the world plays")
            TestWorldPlaying = true
            tick()
            assert(Windows[1].hidden ~= true, "panel back once the world plays")
        """)

    def test_icon_layout_is_a_column_of_glyph_buttons_and_switches_back(self):
        """v69: the icon layout keeps every button and its handler, drawn as a
        narrow column: + (create), - (delete), A (appoint, yellow), eye (view),
        C/H (activity: cold yellow, hot red), T (back to text)."""
        lua = self.runtime("CreateButtons = CreateButtons, TogglePanelCollapsed = TogglePanelCollapsed")
        lua.execute(r"""
            __active_mods = {
                { uid = "supreme_commander_domain_20", location = "/mock-mod" },
            }
            prototype.CreateButtons({})
            assert(table.getn(Buttons) == 6)
            assert(Buttons[6].label.text == "Icons", "text layout offers icons, got " .. tostring(Buttons[6].label.text))

            -- Switch to icons with the layout button.
            Buttons[6].OnClick()
            for index = 1, 6 do
                assert(Buttons[index].width == 36 and Buttons[index].height == 36,
                    "icon " .. index .. " is square, got " .. tostring(Buttons[index].width))
            end
            -- Buttons[] is creation order (draw, appoint, delete, view, activity,
            -- layout). On screen the icons run in one horizontal row across the
            -- top, 6 px apart: + - A eye C/H T, left to right.
            local slotOf = { [1] = 0, [3] = 1, [2] = 2, [4] = 3, [5] = 4, [6] = 5 }
            for index = 1, 6 do
                assert(Buttons[index].y == 8, "one row, got y " .. tostring(Buttons[index].y))
                assert(Buttons[index].x == 8 + slotOf[index] * 42,
                    "slot of button " .. index .. ", got " .. tostring(Buttons[index].x))
            end
            assert(Buttons[1].label.text == "+", "create is +, got " .. tostring(Buttons[1].label.text))
            assert(Buttons[3].label.text == "-", "delete is -, got " .. tostring(Buttons[3].label.text))
            assert(Buttons[2].label.text == "A", "appoint is A, got " .. tostring(Buttons[2].label.text))
            assert(Buttons[4].label.text == "", "view has no letter, the eye is a texture")
            assert(Buttons[5].label.text == "C", "cold by default, got " .. tostring(Buttons[5].label.text))
            assert(Buttons[6].label.text == "T", "back to text, got " .. tostring(Buttons[6].label.text))

            -- Assist is yellow; cold is yellow too, hot is red.
            assert(Buttons[2].label.color == "ffffd800", "assist is yellow")
            assert(Buttons[5].label.color == "ffffd800", "cold is yellow")

            -- Activity shows both states at once: C yellow, H red. The glyphs are
            -- a description of the function, not a state of the button.
            assert(Buttons[5].hotLabel.text == "H", "hot glyph, got " .. tostring(Buttons[5].hotLabel.text))
            assert(Buttons[5].hotLabel.color == "ffff3b30", "hot is red")
            assert(Buttons[5].hotLabel.visible == true, "hot glyph is shown in the icon layout")
            -- Pressing it arms the mode (the face lights), the glyphs do not change.
            Buttons[5].OnClick()
            assert(Buttons[5].label.text == "C", "C stays, got " .. tostring(Buttons[5].label.text))
            assert(Buttons[5].label.color == "ffffd800", "C stays yellow")
            assert(Buttons[5].hotLabel.text == "H", "H stays, got " .. tostring(Buttons[5].hotLabel.text))
            assert(Buttons[5].hotLabel.color == "ffff3b30", "H stays red")
            assert(Buttons[5].label.centred ~= true, "C sits left in the icon")

            -- The eye is a texture from the mod folder, one per view mode.
            local eyeWas = Buttons[4].eye.texture
            assert(string.find(eyeWas, "/textures/domain/eye_all.png", 1, true), "eye_all, got " .. tostring(eyeWas))
            assert(Buttons[4].eye.hidden ~= true, "eye shown in the icon layout")
            Buttons[4].OnClick()
            assert(string.find(Buttons[4].eye.texture, "eye_none.png", 1, true), "closed eye for none")
            Buttons[4].OnClick()
            assert(string.find(Buttons[4].eye.texture, "eye_hover.png", 1, true), "arrow for cursor")
            Buttons[4].OnClick()
            assert(string.find(Buttons[4].eye.texture, "eye_own.png", 1, true), "crossed eye for own")
            Buttons[4].OnClick()
            assert(string.find(Buttons[4].eye.texture, "eye_own_hover.png", 1, true), "cursor over faded eye")
            Buttons[4].OnClick()
            assert(string.find(Buttons[4].eye.texture, "eye_all.png", 1, true), "back to open eye")

            -- Folded icon column: the window is the column plus the chrome.
            prototype.TogglePanelCollapsed()
            local client = Windows[1].ClientGroup
            assert(client.Width() == 8 + 246 + 8, "folded icon client width, got " .. tostring(client.Width()))
            assert(Windows[1].minimumResize[1] == 272, "icon minimum width, got " .. tostring(Windows[1].minimumResize[1]))
            prototype.TogglePanelCollapsed()

            -- And back to text: 150 px buttons, labels in words.
            Buttons[6].OnClick()
            assert(Buttons[1].width == 150 and Buttons[1].height == 26, "text buttons are back")
            assert(Buttons[1].label.text == "Create Domain", "text label, got " .. tostring(Buttons[1].label.text))
            assert(Buttons[6].label.text == "Icons", "text layout button, got " .. tostring(Buttons[6].label.text))
            assert(Buttons[2].label.color == "ffffffff", "colours are reset in text layout")
            assert(Buttons[5].hotLabel.visible == false, "H is hidden in the text layout")
            assert(Buttons[4].eye.hidden == true, "eye texture is hidden in the text layout")
            assert(Buttons[5].label.centred == true, "the activity label is centred again")
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
