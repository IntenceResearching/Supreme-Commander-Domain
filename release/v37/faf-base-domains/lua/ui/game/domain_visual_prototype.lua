-- Local UI renderer and input modes for rectangular domains.
-- Domain ownership and engineer membership remain Sim-owned and automatic:
-- the UI exposes Draw, Delete and a three-state view mode (all / none /
-- cursor-hover), the Sim keeps the roster filled.
local Dragger = import("/lua/maui/dragger.lua").Dragger
local DraggerInit = Dragger.__init
local Group = import("/lua/maui/group.lua").Group
local Bitmap = import("/lua/maui/bitmap.lua").Bitmap
local UIUtil = import("/lua/ui/uiutil.lua")
local LayoutHelpers = import("/lua/maui/layouthelpers.lua")
local LineShapeClass = import("/lua/ui/game/shapes/LineShape.lua").LineShape
local WorldMesh = import("/lua/ui/controls/worldmesh.lua").WorldMesh
local CommandMeshResources = import("/lua/ui/game/commandmeshes.lua").commandMeshResources
local WorldViewManager = import("/lua/ui/game/worldview.lua")

local RectangleVertexCount = 4
local MinimumRectangleSideLength = 1
local MinimumRectangleArea = 16
local MinimumClickMovementSquared = 16
local PreviewThickness = 0.35

-- v22 visual style: a Supreme Commander HUD reads as thin, dim outlines with
-- thick bright corner brackets and small edge ticks - not as one uniform box.
-- Everything here is a screen-space LineShape (UI_DrawLine), so the look is
-- detail-level driven: many domains fall back to a cheaper rendering instead of
-- flooding the frame with draw calls.
local OutlineThickness = 0.12      -- thin perimeter line
local BracketThickness = 0.42      -- thick corner brackets
local TickThickness = 0.26         -- small mid-edge ticks
local BracketFraction = 0.22       -- bracket length as a share of the edge
local TickLength = 2.4             -- tick length in metres (points inward)
-- How far a cold domain's border is washed towards white.
local ColdOutlineWhiten = 0.45
local ColdBracketWhiten = 0.55
local ColdHighlightWhiten = 0.65
local OutlineDimFactor = 0.55      -- multiplier applied to the army colour
local HighlightMix = 0.55          -- mix towards white when hovered
local PulseAmplitude = 0.28        -- bracket thickness wobble
local PulsePeriodSeconds = 2.6
local DetailFullLimit = 12         -- up to this many domains: brackets + ticks
local DetailBracketLimit = 40      -- up to this many: brackets only, then outline
local AnimateEveryFrames = 2       -- pulsing is throttled, not per-frame work

-- FAF's Lua runtime does not expose math.huge; this generous limit also rejects infinities.
local MaximumFiniteInput = 1000000000

local Visuals = {}
local CurrentMode = false -- false, "draw", or "delete"
local ActiveDragger = false

-- v19 domain panel: one movable, semi-transparent, collapsible window replaces
-- the old fixed left-bottom button stack and the HUD text lines. The window
-- keeps its own position in the preference file, so a player can move it away
-- from other mods' UI instead of fighting over fixed screen offsets, and it
-- lists every domain from the sync stream (including domains with no jobs)
-- instead of only the ones present in the last jobs snapshot.
local Panel = false
local PanelBackdrop = false
local PanelFrame = false
local PanelRowsGroup = false
local PanelSummary = false
local PanelJobsLine = false
local PanelRows = {}
local PanelActions = {}
local PanelCollapsed = false
local PanelExpandedHeight = false
-- v35: the list scrolls and the window grows itself to fit its rows, so a base
-- with fifteen or thirty domains is a list the player can read, not a wall of
-- "+N below" with no way to reach the rest.
local PanelScroll = 0             -- index of the first visible row minus one
local PanelRenderedCapacity = 0   -- rows painted last time (resize watch)
local PanelRenderedCount = -1     -- domains painted last time (follow the end)
local PanelWheelStep = 3          -- rows per mouse wheel notch
local PanelWheelNotchLimit = 4    -- one event never scrolls more than this
local WheelNotchRotation = 120    -- FAF reports one notch as +/-120
local DomainState = {}       -- domain id -> merged upsert/staff/jobs state
local JobsSummaryText = "no scan data yet"
local DrawButton = false
local DeleteButton = false
local ViewButton = false
local FrameDriver = false
local AnimationClock = 0
local AnimationFrame = 0
local LastCursorPosition = false
local LastCursorScreenX = false
local LastCursorScreenY = false

-- Forward declaration: CreateVisual runs before the view-mode section below and
-- must re-apply the current mode to the shapes it just created.
local ApplyVisualVisibility = false

-- v27 default position, measured against the player's own screenshots
-- (image-4.png, image-5.png): the stock top-left corner stacks the resource bar
-- (about 66 px tall) and the selected-unit order row (about 120 px tall, roughly
-- 265 px wide), plus a column of unit icons down the left edge. The panel opens
-- right of and below all three, and it starts collapsed so it covers no map
-- until the player wants the list. The preference id gains a suffix because a
-- stored v19-v26 position would otherwise win over the new default; the panel
-- stays freely draggable and remembers where it is put.
local PanelPreferenceId = "supreme_commander_domain_panel_v3"
local PanelDefaultLeft = 200
local PanelDefaultTop = 124
local PanelDefaultRight = 800
local PanelDefaultBottom = 464
local PanelRowHeight = 15
local PanelRowFontSize = 11
local PanelRowLimit = 32
-- Folded height: room for the title bar, the two totals lines and the three
-- buttons, so a folded panel is still a usable block instead of two stray lines.
local PanelCollapsedHeight = 120
local PanelMinimumHeight = 150
local PanelButtonWidth = 112
local PanelButtonHeight = 26
local PanelButtonGap = 6
local PanelMinimumWidth = 600
-- Window height spent on the title bar and frame, and on the two header lines
-- plus the button row: the remainder is the space the domain rows may use.
local PanelWindowChrome = 40
local PanelRowsOverhead = PanelButtonHeight + 28

-- v21 view modes: which domains are drawn in the world at all. v28 adds the
-- two "own" modes, so one button now walks five states in this order:
--   "all"      - every synced domain the client may see (own + allies)
--   "none"     - no borders and no beacons, the panel stays untouched
--   "hover"    - only the domain whose walls contain the mouse cursor
--   "own"      - only the zones of the controlled army, allies excluded
--   "ownHover" - the same filter, but only the own zone under the cursor
local ViewModePreferenceId = "supreme_commander_domain_view"
local ViewModeOrder = { "all", "none", "hover", "own", "ownHover" }
-- Labels stay short: the button is 100 px wide.
local ViewModeLabels = {
    all = "all",
    none = "none",
    hover = "cursor",
    own = "own",
    ownHover = "own cursor",
}
local ViewMode = "all"
local PanelColorNormal = "ffe3e3e3"
local PanelColorDim = "ffb9b9b9"
local PanelColorWarn = "ffffd479"
local PanelColorAlarm = "ffff8a7a"
-- Our own backdrop: the stock window frame comes from skinnable textures, and
-- with some UI mods they are almost invisible, which left the panel as floating
-- text without edges. A solid 1px frame plus a 90% dark fill always reads as a
-- panel, and the fill keeps it "slightly" translucent instead of see-through.
local PanelFrameColor = "ff5e7c8c"
local PanelBackdropColor = "e60b0f12"

local function IsFiniteNumber(value)
    return type(value) == "number"
        and value == value
        and value >= -MaximumFiniteInput
        and value <= MaximumFiniteInput
end

local function IsValidPosition(position)
    return type(position) == "table"
        and IsFiniteNumber(position[1])
        and IsFiniteNumber(position[2])
        and IsFiniteNumber(position[3])
end

local function IsValidRectangle(polygon)
    if type(polygon) ~= "table" or table.getn(polygon) ~= RectangleVertexCount then
        return false
    end

    local count = RectangleVertexCount

    for index = 1, count do
        if not IsValidPosition(polygon[index]) then
            return false
        end
    end

    return true
end

local function GetMapBounds()
    local scenarioInfo = SessionGetScenarioInfo()
    local size = scenarioInfo and scenarioInfo.size
    if type(size) ~= "table" or not IsFiniteNumber(size[1]) or not IsFiniteNumber(size[2]) then
        return false
    end

    return size[1], size[2]
end

local function GetWorldPosition(worldView, screenX, screenY)
    local position = UnProject(worldView, { screenX, screenY })
    if not IsValidPosition(position) then
        return false, "The cursor is not over the map"
    end

    local mapSizeX, mapSizeZ = GetMapBounds()
    if mapSizeX and (position[1] < 0 or position[1] > mapSizeX
        or position[3] < 0 or position[3] > mapSizeZ)
    then
        return false, "The boundary must stay inside the map"
    end

    return { position[1], position[2], position[3] }
end

local function GetOwnerColor(owner)
    local armies = GetArmiesTable()
    local armyData = armies and armies.armiesTable and armies.armiesTable[owner]
    local color = armyData and armyData.color
    if type(color) == "string" and color ~= "" then
        return color
    end

    return "ffffff"
end

local function DestroyVisual(id)
    local visual = Visuals[id]
    if not visual then
        return
    end

    for _, shape in pairs(visual.Shapes) do
        if shape then
            pcall(function()
                shape:Destroy()
            end)
        end
    end

    if visual.Marker then
        pcall(function()
            visual.Marker:Destroy()
        end)
    end

    Visuals[id] = nil
end

local function GetPolygonCenter(polygon)
    local count = table.getn(polygon)
    local twiceArea = 0
    local centerX = 0
    local centerZ = 0
    local averageY = 0

    for index = 1, count do
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        local current = polygon[index]
        local following = polygon[nextIndex]
        local cross = current[1] * following[3] - following[1] * current[3]
        twiceArea = twiceArea + cross
        centerX = centerX + (current[1] + following[1]) * cross
        centerZ = centerZ + (current[3] + following[3]) * cross
        averageY = averageY + current[2]
    end

    if math.abs(twiceArea) > 0.0001 then
        centerX = centerX / (3 * twiceArea)
        centerZ = centerZ / (3 * twiceArea)
    else
        centerX = 0
        centerZ = 0
        for _, point in pairs(polygon) do
            centerX = centerX + point[1]
            centerZ = centerZ + point[3]
        end
        centerX = centerX / count
        centerZ = centerZ / count
    end

    return { centerX, (averageY / count) + 1, centerZ }
end

local function CopyPolygon(polygon)
    local copy = {}
    for index = 1, table.getn(polygon) do
        local point = polygon[index]
        table.insert(copy, { point[1], point[2], point[3] })
    end

    return copy
end

-- Standard crossing-number test in the XZ plane. Domains are validated
-- rectangles, but the synced polygon is generic, so the generic test is used.
local function PolygonContainsPosition(polygon, position)
    local count = table.getn(polygon)
    if count < 3 or not IsValidPosition(position) then
        return false
    end

    local inside = false
    local previous = count
    for index = 1, count do
        local a = polygon[index]
        local b = polygon[previous]
        if (a[3] > position[3]) ~= (b[3] > position[3]) then
            local crossingX = a[1]
                + (position[3] - a[3]) * (b[1] - a[1]) / (b[3] - a[3])
            if position[1] < crossingX then
                inside = not inside
            end
        end
        previous = index
    end

    return inside
end

-- LineShape and WorldMesh are engine controls: SetHidden exists in FAF's
-- Control API, Hide/Show are the older aliases. Both are attempted defensively
-- so an engine without one of them never breaks the overlay.
local function SetControlHidden(control, hidden)
    if not control then
        return
    end

    if hidden == true then
        local ok = pcall(function()
            control:SetHidden(true)
        end)
        if not ok then
            pcall(function()
                control:Hide()
            end)
        end
    else
        local ok = pcall(function()
            control:SetHidden(false)
        end)
        if not ok then
            pcall(function()
                control:Show()
            end)
        end
    end
end

local function SetVisualHidden(visual, hidden)
    if not visual or visual.Hidden == hidden then
        return
    end

    visual.Hidden = hidden
    for _, shape in pairs(visual.Shapes) do
        SetControlHidden(shape, hidden)
    end
    for _, shape in pairs(visual.Brackets or {}) do
        SetControlHidden(shape, hidden)
    end
    SetControlHidden(visual.Marker, hidden)
end

-- Hover feedback: the thin outline steps up to the owner colour and the thick
-- brackets go bright, then back again - no extra shapes are created for it.
local function PaintVisual(visual)
    local colors = visual and visual.Colors
    if not colors then
        return
    end

    local highlighted = visual.Highlighted == true
    local outlineColor = highlighted and colors.Bracket or colors.Outline
    local bracketColor = highlighted and colors.Highlight or colors.Bracket

    for _, shape in pairs(visual.Shapes) do
        pcall(function()
            shape.Color = outlineColor
        end)
    end
    for _, shape in pairs(visual.Brackets or {}) do
        pcall(function()
            shape.Color = bracketColor
        end)
    end
end

local function ApplyVisualHighlight(visual, highlighted)
    if not visual or visual.Highlighted == highlighted then
        return
    end

    visual.Highlighted = highlighted
    PaintVisual(visual)
end


local function CreateAssistMarker(position)
    local assist = CommandMeshResources and CommandMeshResources.Guard
    if not assist then
        WARN("Supreme Commander Domain E2: stock Guard/Assist mesh was not found")
        return false
    end

    local marker = false
    local ok, errorMessage = pcall(function()
        marker = WorldMesh()
        marker:SetMesh({
            MeshName = assist[1],
            TextureName = assist[2],
            ShaderName = "RallyPoint",
            UniformScale = 0.10,
        })
        marker:SetLifetimeParameter(10)
        marker:SetStance(position)
        marker:SetHidden(false)
    end)

    if not ok then
        if marker then
            pcall(function()
                marker:Destroy()
            end)
        end
        WARN("Supreme Commander Domain E2: could not create stock Assist marker: " .. tostring(errorMessage))
        return false
    end

    return marker
end

-- Colours arrive as "rrggbb" (army colour) or "aarrggbb"; the engine draws the
-- lines with whatever the string carries, so only the RGB part is manipulated
-- and the alpha prefix is dropped deliberately (full opacity outline).
local function NormalizeColor(value)
    if type(value) ~= "string" then
        return "ffffff"
    end

    local hex = string.lower(value)
    if string.len(hex) == 8 then
        hex = string.sub(hex, 3)
    end
    if string.len(hex) ~= 6 then
        return "ffffff"
    end

    return hex
end

local function ParseColor(hex)
    local r = tonumber(string.sub(hex, 1, 2), 16)
    local g = tonumber(string.sub(hex, 3, 4), 16)
    local b = tonumber(string.sub(hex, 5, 6), 16)
    if not IsFiniteNumber(r) or not IsFiniteNumber(g) or not IsFiniteNumber(b) then
        return 255, 255, 255
    end

    return r, g, b
end

local function ClampChannel(value)
    local rounded = math.floor(value + 0.5)
    if rounded < 0 then
        return 0
    end
    if rounded > 255 then
        return 255
    end

    return rounded
end

-- factor < 1 darkens towards black, `towardsWhite` > 0 lightens instead, which
-- is how the hover highlight stays inside the owner's own colour family.
local function MixColor(value, factor, towardsWhite)
    local hex = NormalizeColor(value)
    local r, g, b = ParseColor(hex)
    local targetR, targetG, targetB = 0, 0, 0
    if towardsWhite then
        targetR, targetG, targetB = 255, 255, 255
    end

    return string.format(
        "%02x%02x%02x",
        ClampChannel(r + (targetR - r) * factor),
        ClampChannel(g + (targetG - g) * factor),
        ClampChannel(b + (targetB - b) * factor)
    )
end

-- v33: a cold domain keeps the owner's hue but is washed towards white, so a
-- glance tells "this zone only remembers what was destroyed" from "this zone is
-- working". Nothing else about the decoration changes.
local function GetVisualColors(ownerColor, active)
    local hex = NormalizeColor(ownerColor)
    if active == false then
        return {
            Outline = MixColor(hex, ColdOutlineWhiten, true),
            Bracket = MixColor(hex, ColdBracketWhiten, true),
            Highlight = MixColor(hex, ColdHighlightWhiten, true),
        }
    end

    return {
        Outline = MixColor(hex, OutlineDimFactor, false),
        Bracket = hex,
        Highlight = MixColor(hex, HighlightMix, true),
    }
end

-- Which parts of the decoration a domain gets. With an uncapped number of
-- domains this keeps the per-frame draw count bounded: full decoration for the
-- first dozen, brackets-only up to 40, plain outline beyond that.
local function GetDetailLevel()
    local count = 0
    for _ in pairs(Visuals) do
        count = count + 1
    end

    if count <= DetailFullLimit then
        return "full"
    end
    if count <= DetailBracketLimit then
        return "brackets"
    end

    return "outline"
end

local function PointAlong(fromPoint, toPoint, t)
    return {
        fromPoint[1] + (toPoint[1] - fromPoint[1]) * t,
        fromPoint[2] + (toPoint[2] - fromPoint[2]) * t,
        fromPoint[3] + (toPoint[3] - fromPoint[3]) * t,
    }
end

local function CreateLine(worldView, fromPoint, toPoint, color, thickness)
    local shape = LineShapeClass(worldView, fromPoint, toPoint, 1, color, thickness)
    return shape
end

local function DrawPolygonLines(worldView, polygon, color, thickness, target)
    local count = table.getn(polygon)
    for index = 1, count do
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        -- FAF's CreateLineShape helper omits the constructor's `size` argument,
        -- shifting color/thickness and producing invalid colors at render time.
        local shape = LineShapeClass(
            worldView,
            polygon[index],
            polygon[nextIndex],
            1,
            color,
            thickness
        )
        table.insert(target, shape)
    end
end

-- Thick corner brackets plus a small inward tick on every edge. The bracket is
-- the part of the edge nearest the corner; the thin outline (drawn separately)
-- keeps the whole zone readable from far away.
local function DrawDomainDecoration(worldView, polygon, center, colors, detail, visual)
    local count = table.getn(polygon)
    for index = 1, count do
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        local fromPoint = polygon[index]
        local toPoint = polygon[nextIndex]

        local startBracket = CreateLine(
            worldView,
            fromPoint,
            PointAlong(fromPoint, toPoint, BracketFraction),
            colors.Bracket,
            BracketThickness
        )
        table.insert(visual.Brackets, startBracket)

        local endBracket = CreateLine(
            worldView,
            PointAlong(toPoint, fromPoint, BracketFraction),
            toPoint,
            colors.Bracket,
            BracketThickness
        )
        table.insert(visual.Brackets, endBracket)

        if detail == "full" then
            local middle = PointAlong(fromPoint, toPoint, 0.5)
            local toCenterX = center[1] - middle[1]
            local toCenterZ = center[3] - middle[3]
            local lengthSq = toCenterX * toCenterX + toCenterZ * toCenterZ
            if lengthSq > 0.0001 then
                local scale = TickLength / math.sqrt(lengthSq)
                local tick = CreateLine(
                    worldView,
                    middle,
                    { middle[1] + toCenterX * scale, middle[2], middle[3] + toCenterZ * scale },
                    colors.Bracket,
                    TickThickness
                )
                table.insert(visual.Brackets, tick)
            end
        end
    end
end

local function CreateVisual(domain)
    if type(domain) ~= "table"
        or not IsFiniteNumber(domain.Id)
        or not IsFiniteNumber(domain.Owner)
        or not IsValidRectangle(domain.Polygon)
    then
        WARN("Supreme Commander Domain E2: ignored invalid visual-domain sync data")
        return
    end

    DestroyVisual(domain.Id)

    local ownerColor = GetOwnerColor(domain.Owner)
    local cold = domain.Active ~= true
    local colors = GetVisualColors(ownerColor, not cold)
    local center = GetPolygonCenter(domain.Polygon)
    local visual = {
        Shapes = {},        -- thin perimeter lines
        Brackets = {},      -- thick corner brackets and edge ticks
        Marker = false,
        StaffCount = IsFiniteNumber(domain.StaffCount) and domain.StaffCount or 0,
        Owner = domain.Owner,
        OwnerColor = ownerColor,
        Active = not cold,
        Cold = cold,
        Polygon = CopyPolygon(domain.Polygon),
        Colors = colors,
        Detail = false,
        Highlighted = false,
        Hidden = false,
    }
    Visuals[domain.Id] = visual

    -- The detail level is chosen after registering the domain, so the limit
    -- counts this zone too and the Nth zone is the one that gets cheaper.
    -- v26: this used to be read one statement *before* its `local` line, and
    -- FA's strict globals turned that read into "access to nonexistent global
    -- variable detail": CreateVisual aborted, so borders and beacons were never
    -- drawn at all (game_28256372). Assign the field after the declaration.
    local detail = GetDetailLevel()
    visual.Detail = detail

    for viewName, view in pairs(WorldViewManager.GetWorldViews()) do
        if view and viewName ~= "MiniMap" then
            local ok, errorMessage = pcall(function()
                DrawPolygonLines(
                    view,
                    visual.Polygon,
                    colors.Outline,
                    OutlineThickness,
                    visual.Shapes
                )
                if detail ~= "outline" then
                    DrawDomainDecoration(
                        view,
                        visual.Polygon,
                        center,
                        colors,
                        detail,
                        visual
                    )
                end
            end)

            if not ok then
                WARN("Supreme Commander Domain E2: could not draw polygon boundary: " .. tostring(errorMessage))
            end
        end
    end

    visual.Marker = CreateAssistMarker(center)

    -- A domain that appears while "none"/"hover" is active must not flash on
    -- screen until the next re-apply.
    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    else
        SetVisualHidden(visual, ViewMode ~= "all")
    end
end

local function Counter(value)
    if IsFiniteNumber(value) and value >= 0 then
        return math.floor(value)
    end
    return 0
end

local function EnsureDomainState(id)
    if not IsFiniteNumber(id) then
        return false
    end

    local state = DomainState[id]
    if not state then
        state = {
            Id = id,
            Owner = false,
            Staff = 0,
            Repair = 0,
            Rebuild = 0,
            Assist = 0,
            Workers = 0,
            Cap = 0,
            Anchor = false,
            Unbuilt = 0,
            Pending = 0,
            Scanned = false,
            Active = false,
        }
        DomainState[id] = state
    end

    return state
end

-- Open a panel row: rows are pooled, because a full snapshot arrives every
-- five seconds and recreating one Text control per domain would churn the UI.
local function GetPanelRow(index)
    local row = PanelRows[index]
    if row then
        return row
    end

    if not PanelRowsGroup then
        return false
    end

    row = UIUtil.CreateText(PanelRowsGroup, "", PanelRowFontSize, UIUtil.bodyFont, true)
    row:DisableHitTest()
    LayoutHelpers.AtLeftTopIn(row, PanelRowsGroup, 2, (index - 1) * PanelRowHeight)
    LayoutHelpers.DepthOverParent(row, PanelRowsGroup, 1)
    PanelRows[index] = row
    return row
end

-- Jobs snapshots contain every army and carry no ownership, so they are merged
-- into the domain state instead of rebuilding the panel: a domain that merely
-- has no jobs (the v18 panel hid exactly those) still keeps its row.
local function ApplyJobsSnapshot(event)
    local metrics = type(event.Metrics) == "table" and event.Metrics or {}

    if type(event.Domains) == "table" then
        for _, domain in pairs(event.Domains) do
            if type(domain) == "table" and IsFiniteNumber(domain.Id) then
                local state = EnsureDomainState(domain.Id)
                if state then
                    state.Scanned = true
                    state.Workers = Counter(domain.JobWorkers)
                    local cap = Counter(domain.JobWorkerCap)
                    if cap <= 0 then
                        -- Older snapshots could omit the cap; fall back to the
                        -- Sim default instead of rendering "wrk 4/0".
                        cap = state.Cap > 0 and state.Cap or 6
                    end
                    state.Cap = cap
                    state.Unbuilt = Counter(domain.UnrebuiltStructures)
                    state.Pending = Counter(domain.PendingRebuilds)
                    state.Repair = 0
                    state.Rebuild = 0
                    state.Assist = 0
                    state.Anchor = false
                    if type(domain.Jobs) == "table" then
                        for _, job in pairs(domain.Jobs) do
                            if type(job) == "table" then
                                if job.Kind == "repair" then
                                    state.Repair = state.Repair + 1
                                elseif job.Kind == "rebuild" then
                                    state.Rebuild = state.Rebuild + 1
                                elseif job.Kind == "assist" then
                                    state.Assist = state.Assist + 1
                                end
                                if job.Anchor then
                                    state.Anchor = true
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    JobsSummaryText = string.format(
        "jobs %d | done %d | rejects %d | errors %d",
        Counter(metrics.Assigned),
        Counter(metrics.Completed),
        Counter(metrics.Rejects),
        Counter(metrics.Errors)
    )
end

local function ReadFocusArmy()
    local ok, army = pcall(GetFocusArmy)
    if ok and IsFiniteNumber(army) then
        return math.floor(army)
    end

    return false
end

-- ---------------------------------------------------------------------------
-- E7: an enemy must never see someone else's domain. The engine offers no
-- per-client sync channel - the whole simulation is replicated and the Sim
-- `Sync` table is broadcast to every client - so the only place where the
-- requirement can actually be enforced is the overlay itself: a hostile domain
-- is never drawn, never highlighted and never revealed by the cursor mode.
-- Own army, allies on the same team and observers keep the full view.
-- ---------------------------------------------------------------------------
local FocusArmyCache = false
local OwnerVisibilityCache = {}

local function IsOwnerVisible(owner)
    if not IsFiniteNumber(owner) then
        return false
    end

    local cached = OwnerVisibilityCache[owner]
    if cached ~= nil then
        return cached
    end

    local focusArmy = FocusArmyCache
    if not IsFiniteNumber(focusArmy) or focusArmy <= 0 then
        -- Observer, replay or an engine without a focus army: show everything.
        OwnerVisibilityCache[owner] = true
        return true
    end

    if owner == focusArmy then
        OwnerVisibilityCache[owner] = true
        return true
    end

    -- FAF ships IsEnemy for exactly this relation (lua/ui/override/
    -- ArmiesTable.lua calls IsEnemy(other, focusArmy)).
    local visible = false
    local ok, enemy = pcall(function()
        return IsEnemy(owner, focusArmy)
    end)
    if ok then
        visible = not enemy
    else
        -- Fallback: armies sharing a team share vision.
        local armies = GetArmiesTable()
        local table_ = armies and armies.armiesTable
        local mine = table_ and table_[focusArmy]
        local theirs = table_ and table_[owner]
        visible = mine ~= nil
            and theirs ~= nil
            and mine.team ~= nil
            and mine.team == theirs.team
    end

    OwnerVisibilityCache[owner] = visible
    return visible
end

-- v28: the two "own" modes drop allied zones as well. With no controlled army
-- (observer, replay) there is nothing to call "own", so the filter falls back
-- to the regular visibility rule instead of blanking the whole map.
local function IsOwnArmyDomain(owner)
    local focusArmy = FocusArmyCache
    if not IsFiniteNumber(focusArmy) or focusArmy <= 0 then
        return true
    end

    return owner == focusArmy
end

-- Re-reads the controlled army. Returns true when it changed, so the caller can
-- re-apply the overlay: a campaign cheat that puts the player on a bot's side
-- must immediately hide the domains that are hostile to that side.
local function RefreshFocusArmy()
    local focusArmy = ReadFocusArmy()
    if focusArmy ~= FocusArmyCache then
        FocusArmyCache = focusArmy
        OwnerVisibilityCache = {}
        return true
    end

    return false
end

-- Sorted ids of the domains this panel should list: the focused player's own
-- domains, plus any domain whose owner is still unknown (a snapshot can arrive
-- before its upsert). With no focused army (observer/replay) every domain is
-- listed and tagged with its owner.
local function GetPanelDomainIds()
    local focusArmy = ReadFocusArmy()
    local showOthers = (not focusArmy) or focusArmy <= 0
    local ids = {}

    for id, state in pairs(DomainState) do
        local include = true
        if not showOthers and state.Owner ~= false and state.Owner ~= focusArmy then
            include = false
        end
        if include then
            table.insert(ids, id)
        end
    end

    table.sort(ids, function(a, b) return a < b end)
    return ids, showOthers
end

local function BuildRowText(state, showOwner)
    local text = string.format(
        "#%d  eng %d  rep %d  reb %d  unbuilt %d  wrk %d/%d",
        state.Id,
        state.Staff,
        state.Repair,
        state.Rebuild,
        state.Unbuilt,
        state.Workers,
        state.Cap
    )

    if state.Pending > 0 then
        text = text .. "  queued " .. tostring(state.Pending)
    end

    if showOwner and IsFiniteNumber(state.Owner) then
        text = "[" .. tostring(state.Owner) .. "] " .. text
    end

    return text
end

local function GetRowColor(state)
    if state.Staff == 0 then
        if state.Unbuilt > 0 or state.Rebuild > 0 or state.Repair > 0 then
            -- Work exists but no engineer is assigned: exactly the state the
            -- stress test showed and a player has to see at a glance.
            return PanelColorAlarm
        end

        -- An idle domain needs no attention, but "eng 0" is dimmed so the
        -- staffed domains stand out.
        return PanelColorDim
    end

    if state.Unbuilt > 0 then
        return PanelColorWarn
    end

    return PanelColorNormal
end

-- Rows are plain Text controls: they do not clip, so a long list used to paint
-- over the buttons (game_28256372 screenshot). Only as many rows as fit between
-- the jobs line and the buttons are shown; the rest is reported in the summary.
-- The capacity is taken from the expanded height, not from the live group: the
-- panel opens collapsed, and a folded group would otherwise report every row as
-- hidden.
local function GetPanelRowsHeight()
    if PanelRowsGroup and not PanelCollapsed then
        local ok, value = pcall(PanelRowsGroup.Height, PanelRowsGroup)
        if ok and type(value) == "number" and value > 0 then
            return value
        end
    end

    local expanded = PanelExpandedHeight or (PanelDefaultBottom - PanelDefaultTop)
    return expanded - PanelWindowChrome - PanelRowsOverhead
end

local function GetVisibleRowCount()
    local height = GetPanelRowsHeight()
    if height < PanelRowHeight then
        height = PanelRowHeight
    end

    local capacity = math.floor(height / PanelRowHeight)
    if capacity < 1 then
        capacity = 1
    end
    if capacity > PanelRowLimit then
        capacity = PanelRowLimit
    end
    return capacity
end

--- v35: a list taller than the window is not something the player should have
--- to fix by guessing that the window can be resized. The panel grows itself to
--- fit its rows (up to PanelRowLimit); only a list longer than the screen
--- scrolls, and only then the "+N below" / "N above" counters matter.
local function EnsurePanelFitsRows(count)
    if not Panel or PanelCollapsed then
        return
    end

    local rows = count
    if rows > PanelRowLimit then
        rows = PanelRowLimit
    end
    local needed = PanelWindowChrome + PanelRowsOverhead + rows * PanelRowHeight

    local heightOk, height = pcall(function()
        return Panel.Height()
    end)
    if not heightOk or not IsFiniteNumber(height) or needed <= height then
        return
    end

    pcall(function()
        Panel.Bottom:Set(Panel.Top() + needed)
    end)
    if not PanelExpandedHeight or needed > PanelExpandedHeight then
        PanelExpandedHeight = needed
    end
end

--- v35: opening the list is the player's "fit it to what you have" gesture.
local function FitPanelToRows()
    if not Panel then
        return
    end

    local ids = GetPanelDomainIds()
    EnsurePanelFitsRows(table.getn(ids))
end

local function GetPanelScrollMax(count)
    local capacity = GetVisibleRowCount()
    local max = count - capacity
    if max < 0 then
        max = 0
    end
    return max
end

local function RenderPanel()
    local ids, showOthers = GetPanelDomainIds()
    local count = table.getn(ids)

    -- Grow for new domains and for the first render, never on a plain re-render:
    -- otherwise every frame would undo a window the player dragged smaller.
    if PanelRenderedCount < 0 or count > PanelRenderedCount then
        EnsurePanelFitsRows(count)
    end
    local staffTotal, repairTotal, rebuildTotal, unbuiltTotal = 0, 0, 0, 0
    local idleDomains = 0

    for index = 1, count do
        local state = DomainState[ids[index]]
        staffTotal = staffTotal + state.Staff
        repairTotal = repairTotal + state.Repair
        rebuildTotal = rebuildTotal + state.Rebuild
        unbuiltTotal = unbuiltTotal + state.Unbuilt
        if state.Unbuilt > 0 and state.Staff == 0 then
            idleDomains = idleDomains + 1
        end
    end

    if PanelSummary then
        local summary = string.format(
            "%d domains | %d eng | rep %d reb %d | unbuilt %d",
            count,
            staffTotal,
            repairTotal,
            rebuildTotal,
            unbuiltTotal
        )
        if idleDomains > 0 then
            summary = summary .. " | " .. idleDomains .. " unstaffed"
        end
        local scrollMax = GetPanelScrollMax(count)
        local above = PanelScroll
        local below = scrollMax - PanelScroll
        if above > 0 then
            summary = summary .. " | " .. above .. " above"
        end
        if below > 0 then
            summary = summary .. " | +" .. below .. " below"
        end
        PanelSummary:SetText(summary)
    end

    if PanelJobsLine then
        PanelJobsLine:SetText(JobsSummaryText)
    end

    if not PanelRowsGroup then
        return
    end

    local capacity = GetVisibleRowCount()
    local scrollMax = count - capacity
    if scrollMax < 0 then
        scrollMax = 0
    end

    -- Follow the end of the list when it was already scrolled to the end, so a
    -- freshly drawn domain does not appear below the fold. A list that used to
    -- fit keeps showing its top when it starts to overflow.
    local oldMax = PanelRenderedCount - capacity
    if oldMax < 0 then
        oldMax = 0
    end
    if PanelRenderedCount > capacity and count > PanelRenderedCount and PanelScroll >= oldMax then
        PanelScroll = scrollMax
    end
    if PanelScroll > scrollMax then
        PanelScroll = scrollMax
    end
    if PanelScroll < 0 then
        PanelScroll = 0
    end

    local shown = capacity
    if shown > count then
        shown = count
    end

    if count == 0 then
        local row = GetPanelRow(1)
        if row then
            row:SetText("no domains yet - press Draw, then drag two corners")
            row:SetColor(PanelColorDim)
            row:Show()
        end
        shown = 1
    else
        for index = 1, shown do
            local state = DomainState[ids[index + PanelScroll]]
            local row = GetPanelRow(index)
            if row then
                row:SetText(BuildRowText(state, showOthers))
                row:SetColor(GetRowColor(state))
                row:Show()
            end
        end
    end

    for index = shown + 1, table.getn(PanelRows) do
        PanelRows[index]:Hide()
    end

    PanelRenderedCapacity = capacity
    PanelRenderedCount = count
end

--- v35: public so the wheel handler, tests and any future keybinding scroll the
--- same list. Positive delta shows later rows.
function ScrollPanel(delta)
    if not IsFiniteNumber(delta) or delta == 0 then
        return false
    end

    local ids = GetPanelDomainIds()
    local scrollMax = GetPanelScrollMax(table.getn(ids))
    local nextScroll = PanelScroll + delta
    if nextScroll < 0 then
        nextScroll = 0
    end
    if nextScroll > scrollMax then
        nextScroll = scrollMax
    end

    if nextScroll == PanelScroll then
        return false
    end

    PanelScroll = nextScroll
    RenderPanel()
    return true
end

local function ApplyCollapsedState()
    if not Panel then
        return
    end

    if PanelRowsGroup then
        if PanelCollapsed then
            PanelRowsGroup:Hide()
        else
            PanelRowsGroup:Show()
        end
    end

    local expanded = PanelExpandedHeight or (PanelDefaultBottom - PanelDefaultTop)
    if PanelCollapsed then
        Panel.Bottom:Set(Panel.Top() + PanelCollapsedHeight)
    else
        Panel.Bottom:Set(Panel.Top() + expanded)
    end
end

-- The window close button collapses the list instead of destroying the panel:
-- the three action buttons and the totals stay reachable, and the position is
-- never lost.
local function TogglePanelCollapsed()
    if not Panel then
        return
    end

    if not PanelCollapsed then
        PanelExpandedHeight = math.max(Panel.Height(), PanelMinimumHeight)
        PanelCollapsed = true
    else
        PanelCollapsed = false
    end

    ApplyCollapsedState()
    if not PanelCollapsed then
        FitPanelToRows()
    end
    RenderPanel()
end

local function CreatePanelButton(parent, label, column, onClick)
    local button = UIUtil.CreateButtonStd(parent, "/game/medium-btn/medium", label, 10)
    LayoutHelpers.SetDimensions(button, PanelButtonWidth, PanelButtonHeight)
    LayoutHelpers.AtLeftBottomIn(
        button,
        parent,
        8 + (column - 1) * (PanelButtonWidth + PanelButtonGap),
        8
    )
    LayoutHelpers.DepthOverParent(button, parent, 1)
    button.OnClick = onClick
    table.insert(PanelActions, button)
    return button
end

function ProcessSync(events)
    if type(events) ~= "table" then
        return
    end

    local jobsEvent = false
    local changed = false
    for _, event in ipairs(events) do
        if type(event) == "table" and event.Action == "upsert" then
            CreateVisual(event.Domain)
            if type(event.Domain) == "table" then
                local state = EnsureDomainState(event.Domain.Id)
                if state then
                    state.Owner = event.Domain.Owner
                    state.Staff = Counter(event.Domain.StaffCount)
                    state.Active = event.Domain.Active == true
                    changed = true
                end
            end
        elseif type(event) == "table" and event.Action == "staff" then
            local state = EnsureDomainState(event.Id)
            if state and IsFiniteNumber(event.Count) and event.Count >= 0 then
                if state.Staff ~= Counter(event.Count) then
                    LOG(string.format(
                        "Supreme Commander Domain E2: domain %s staffing synced (%d engineers)",
                        tostring(event.Id),
                        Counter(event.Count)
                    ))
                end
                state.Staff = Counter(event.Count)
                changed = true
            end
            local visual = Visuals[event.Id]
            if visual and IsFiniteNumber(event.Count) and event.Count >= 0 then
                visual.StaffCount = event.Count
            end
        elseif type(event) == "table" and event.Action == "remove" then
            DestroyVisual(event.Id)
            if IsFiniteNumber(event.Id) then
                DomainState[event.Id] = nil
                changed = true
            end
        elseif type(event) == "table" and event.Action == "jobs" then
            jobsEvent = event
        end
    end

    if jobsEvent then
        ApplyJobsSnapshot(jobsEvent)
        changed = true
    end

    -- Sync can arrive before the UI exists; the state is kept and rendered by
    -- CreateButtons, so no event is ever lost in the first seconds of a match.
    if changed and Panel then
        RenderPanel()
    end
end

local function RefreshButtons()
    if DrawButton and DrawButton.label then
        local label = CurrentMode == "draw" and "Draw ON" or "Draw"
        DrawButton.label:SetText(label)
    end

    if DeleteButton and DeleteButton.label then
        local label = CurrentMode == "delete" and "Delete ON" or "Delete"
        DeleteButton.label:SetText(label)
    end

    if StaffButton and StaffButton.label then
        local label = CurrentMode == "staff" and "Staff ON" or "Staff"
        StaffButton.label:SetText(label)
    end

    if ActivityButton and ActivityButton.label then
        local label = CurrentMode == "activity" and "Activity ON" or "Change Activity"
        ActivityButton.label:SetText(label)
    end

    if ViewButton and ViewButton.label then
        local label = ViewModeLabels[ViewMode] or "all"
        ViewButton.label:SetText("View: " .. label)
    end
end

-- ---------------------------------------------------------------------------
-- v21 view modes. The preference is stored through the engine's preference
-- API (GetPreference/SetPreference, lua/user/prefs.lua) inside pcalls: the
-- globals may be absent (older clients, tests) and FAF strict globals raise on
-- unknown reads, so every read happens inside the closure.
-- ---------------------------------------------------------------------------
local function IsKnownViewMode(mode)
    if type(mode) ~= "string" then
        return false
    end

    for index = 1, table.getn(ViewModeOrder) do
        if ViewModeOrder[index] == mode then
            return true
        end
    end

    return false
end

local function ReadViewModePreference()
    local ok, stored = pcall(function()
        return GetPreference(ViewModePreferenceId)
    end)

    if ok and IsKnownViewMode(stored) then
        return stored
    end

    return "all"
end

local function SaveViewModePreference(mode)
    if not IsKnownViewMode(mode) then
        return
    end

    pcall(function()
        SetPreference(ViewModePreferenceId, mode)
    end)
end

-- Recomputes which visuals are drawn. `cursorPosition` is the world position of
-- the mouse (or false when it is off the map); it is only used by "hover".
ApplyVisualVisibility = function(cursorPosition)
    RefreshFocusArmy()

    -- "own" and "ownHover" keep the enemy rule (E7) and additionally hide the
    -- zones of allied armies.
    local restrictToOwn = (ViewMode == "own" or ViewMode == "ownHover")

    local hoveredId = false
    if ViewMode ~= "none" and IsValidPosition(cursorPosition) then
        for id, visual in pairs(Visuals) do
            if visual.Polygon
                and IsOwnerVisible(visual.Owner)
                and (not restrictToOwn or IsOwnArmyDomain(visual.Owner))
                and PolygonContainsPosition(visual.Polygon, cursorPosition)
            then
                hoveredId = id
                break
            end
        end
    end

    for id, visual in pairs(Visuals) do
        local allowed = IsOwnerVisible(visual.Owner)
        if allowed and restrictToOwn then
            allowed = IsOwnArmyDomain(visual.Owner)
        end

        if not allowed then
            -- E7: never shown, in any view mode and not even under the cursor.
            SetVisualHidden(visual, true)
            if ApplyVisualHighlight then
                ApplyVisualHighlight(visual, false)
            end
        else
            if ViewMode == "none" then
                SetVisualHidden(visual, true)
            elseif ViewMode == "hover" or ViewMode == "ownHover" then
                SetVisualHidden(visual, id ~= hoveredId)
            else
                SetVisualHidden(visual, false)
            end

            if ApplyVisualHighlight then
                ApplyVisualHighlight(visual, id == hoveredId)
            end
        end
    end
end

-- Decoration pulse: the bracket thickness breathes around its base value so a
-- live zone reads differently from a static picture. Throttled to every other
-- frame, and skipped entirely while nothing is drawn.
local function AnimateVisuals(delta)
    if not IsFiniteNumber(delta) or delta <= 0 then
        delta = 0.016
    end

    -- The frame driver is also the cheap place to notice that the player was
    -- moved to another side (campaign cheat): visibility is re-applied at once.
    if RefreshFocusArmy() and ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    end

    -- v35: resizing the window changes how many rows fit. Re-render here instead
    -- of waiting for the next sync event, so dragging the panel edge shows more
    -- domains immediately.
    if Panel and not PanelCollapsed and GetVisibleRowCount() ~= PanelRenderedCapacity then
        RenderPanel()
    end

    AnimationClock = AnimationClock + delta
    AnimationFrame = AnimationFrame + 1
    if math.mod(AnimationFrame, AnimateEveryFrames) ~= 0 then
        return
    end
    if ViewMode == "none" then
        return
    end

    local pulse = 1 + PulseAmplitude * math.sin(AnimationClock * 6.2831853 / PulsePeriodSeconds)
    for _, visual in pairs(Visuals) do
        if not visual.Hidden then
            local thickness = BracketThickness * pulse
            if visual.Highlighted then
                thickness = thickness * 1.25
            end
            for _, shape in pairs(visual.Brackets or {}) do
                pcall(function()
                    shape.Thickness = thickness
                end)
            end
        end
    end
end

local function CycleViewMode()
    local current = 1
    for index = 1, table.getn(ViewModeOrder) do
        if ViewModeOrder[index] == ViewMode then
            current = index
            break
        end
    end

    local nextIndex = current + 1
    if nextIndex > table.getn(ViewModeOrder) then
        nextIndex = 1
    end

    ViewMode = ViewModeOrder[nextIndex]
    SaveViewModePreference(ViewMode)
    -- The cursor modes need the stored position; the others start clean.
    if ViewMode ~= "hover" and ViewMode ~= "ownHover" then
        LastCursorPosition = false
    end

    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    end
    RefreshButtons()

    LOG(string.format("Supreme Commander Domain E2: view mode is now \"%s\"", ViewMode))
end

ViewMode = ReadViewModePreference()

-- Mouse motion is the only cheap per-frame signal the engine gives the world
-- view, so hover mode follows the cursor through it and never polls.
local function TrackCursor(worldView, event)
    -- "all" also follows the cursor: the hovered zone highlights in place.
    if ViewMode == "none" or not ApplyVisualVisibility then
        return
    end

    local screenX = event.MouseX
    local screenY = event.MouseY
    if not IsFiniteNumber(screenX) or not IsFiniteNumber(screenY) then
        return
    end

    if LastCursorScreenX == screenX and LastCursorScreenY == screenY then
        return
    end
    LastCursorScreenX = screenX
    LastCursorScreenY = screenY

    local position = GetWorldPosition(worldView, screenX, screenY)
    LastCursorPosition = position or false
    ApplyVisualVisibility(LastCursorPosition)
end

local function CancelActiveDragger()
    local dragger = ActiveDragger
    ActiveDragger = false

    if dragger then
        pcall(function()
            dragger:Destroy()
        end)
    end
end

local function CanActivateMode()
    local gameMain = import("/lua/ui/game/gamemain.lua")
    if gameMain.gameUIHidden or gameMain.IsNISMode() then
        WARN("Supreme Commander Domain E2: domain mode is unavailable while the game UI is hidden")
        return false
    end

    if WorldViewManager.IsInputLocked() then
        WARN("Supreme Commander Domain E2: close the active UI dialog before using a domain mode")
        return false
    end

    return true
end

local function EndCommandMode()
    local commandMode = import("/lua/ui/game/commandmode.lua")
    if commandMode.InCommandMode() then
        commandMode.EndCommandMode(true)
    end
end

local function SetMode(mode)
    if mode and not CanActivateMode() then
        return
    end

    if ActiveDragger then
        CancelActiveDragger()
    end

    if mode then
        EndCommandMode()
    end

    CurrentMode = mode or false
    RefreshButtons()

    if CurrentMode == "draw" then
        LOG("Supreme Commander Domain E2: draw mode enabled; drag between opposite rectangle corners")
    elseif CurrentMode == "delete" then
        LOG("Supreme Commander Domain E2: delete mode enabled; left-click your domains to remove them")
    elseif CurrentMode == "staff" then
        LOG("Supreme Commander Domain E3: staff mode enabled; select engineers, then left-click inside a domain")
    elseif CurrentMode == "activity" then
        LOG("Supreme Commander Domain E4: activity mode enabled; left-click a domain to make it cold or hot")
    else
        LOG("Supreme Commander Domain E2: domain mode disabled")
    end
end

function ToggleCreateMode()
    if CurrentMode == "draw" then
        SetMode(false)
    else
        SetMode("draw")
    end
end

function ToggleActivityMode()
    if CurrentMode == "activity" then
        SetMode(false)
    else
        SetMode("activity")
    end
end

function ToggleStaffMode()
    if CurrentMode == "staff" then
        SetMode(false)
    else
        SetMode("staff")
    end
end

function ToggleDeleteMode()
    if CurrentMode == "delete" then
        SetMode(false)
    else
        SetMode("delete")
    end
end


local function CopyPosition(position)
    return { position[1], position[2], position[3] }
end

local function GetRectangleCorners(first, second)
    if not IsValidPosition(first) or not IsValidPosition(second) then
        return false
    end

    local minX = math.min(first[1], second[1])
    local maxX = math.max(first[1], second[1])
    local minZ = math.min(first[3], second[3])
    local maxZ = math.max(first[3], second[3])
    local middleY = (first[2] + second[2]) * 0.5

    local function MakeCorner(x, z)
        local y = middleY
        if x == first[1] and z == first[3] then
            y = first[2]
        elseif x == second[1] and z == second[3] then
            y = second[2]
        end
        return { x, y, z }
    end

    return {
        MakeCorner(minX, minZ),
        MakeCorner(maxX, minZ),
        MakeCorner(maxX, maxZ),
        MakeCorner(minX, maxZ),
    }, maxX - minX, maxZ - minZ
end

local function DestroyPreviewLines(dragger)
    for _, shape in pairs(dragger.PreviewLines) do
        if shape then
            pcall(function()
                shape:Destroy()
            end)
        end
    end

    dragger.PreviewLines = {}
end

local function DrawPreviewSegment(dragger, first, second)
    local shape = LineShapeClass(
        dragger.WorldView,
        first,
        second,
        1,
        "ffffff00",
        PreviewThickness
    )
    table.insert(dragger.PreviewLines, shape)
end

local function DrawRectanglePreview(dragger, endPoint)
    local corners, width, height = GetRectangleCorners(dragger.StartPoint, endPoint)
    if not corners or width <= 0.01 or height <= 0.01 then
        DestroyPreviewLines(dragger)
        return
    end

    if table.getn(dragger.PreviewLines) ~= RectangleVertexCount then
        DestroyPreviewLines(dragger)
        for index = 1, RectangleVertexCount do
            local nextIndex = index + 1
            if nextIndex > RectangleVertexCount then
                nextIndex = 1
            end
            DrawPreviewSegment(dragger, corners[index], corners[nextIndex])
        end
        return
    end

    for index = 1, RectangleVertexCount do
        local nextIndex = index + 1
        if nextIndex > RectangleVertexCount then
            nextIndex = 1
        end

        local shape = dragger.PreviewLines[index]
        shape.Position1 = corners[index]
        shape.Position2 = corners[nextIndex]
    end
end

local function GetFinalRectangle(first, second)
    local polygon, width, height = GetRectangleCorners(first, second)
    if not polygon then
        return false, "Could not read the rectangle corners"
    end

    if width < MinimumRectangleSideLength or height < MinimumRectangleSideLength then
        return false, "Each rectangle side must be at least 1 map unit"
    end

    if width * height < MinimumRectangleArea then
        return false, "The rectangle is too small to create a domain"
    end

    return polygon
end

local function FinishDraw(dragger, polygon, reason)
    if ActiveDragger == dragger then
        ActiveDragger = false
    end

    if reason then
        WARN("Supreme Commander Domain E2: " .. reason)
    elseif polygon then
        local ok, errorMessage = pcall(function()
            SimCallback({
                Func = "FafBaseDomainsE2Create",
                Args = { Polygon = polygon },
            })
        end)

        if not ok then
            WARN("Supreme Commander Domain E2: could not submit rectangle domain: " .. tostring(errorMessage))
        else
            LOG("Supreme Commander Domain E2: rectangle request submitted; waiting for Sim sync")
        end
    end

    CurrentMode = false
    RefreshButtons()
end

local RectangleDragger = Class(Dragger) {
    __init = function(self, worldView, startPoint)
        DraggerInit(self)
        self.WorldView = worldView
        self.StartPoint = CopyPosition(startPoint)
        self.PreviewLines = {}
        ActiveDragger = self
        PostDragger(worldView:GetRootFrame(), "LBUTTON", self)
    end,

    OnMove = function(self, screenX, screenY)
        local position = GetWorldPosition(self.WorldView, screenX, screenY)
        if position then
            DrawRectanglePreview(self, position)
        else
            DestroyPreviewLines(self)
        end
    end,

    OnRelease = function(self, screenX, screenY)
        local ok, polygon, reason = pcall(function()
            local endPoint, positionReason = GetWorldPosition(self.WorldView, screenX, screenY)
            if not endPoint then
                return false, positionReason or "Release the rectangle on the map"
            end

            return GetFinalRectangle(self.StartPoint, endPoint)
        end)
        if not ok then
            reason = "Rectangle validation failed: " .. tostring(polygon)
            polygon = false
        end

        local finishOk, finishError = pcall(FinishDraw, self, polygon, reason)
        if not finishOk then
            WARN("Supreme Commander Domain E2: could not finish rectangle drawing: " .. tostring(finishError))
            if ActiveDragger == self then
                ActiveDragger = false
            end
            CurrentMode = false
            pcall(RefreshButtons)
        end

        pcall(function()
            self:Destroy()
        end)
    end,

    OnCancel = function(self)
        if ActiveDragger == self then
            ActiveDragger = false
            if CurrentMode == "draw" then
                CurrentMode = false
                RefreshButtons()
            end
        end
        self:Destroy()
    end,

    OnDestroy = function(self)
        DestroyPreviewLines(self)
        Dragger.OnDestroy(self)
    end,
}

local DeleteClickDragger = Class(Dragger) {
    __init = function(self, worldView, screenX, screenY)
        DraggerInit(self)
        self.WorldView = worldView
        self.StartX = screenX
        self.StartY = screenY
        self.Moved = false
        ActiveDragger = self
        PostDragger(worldView:GetRootFrame(), "LBUTTON", self)
    end,

    OnMove = function(self, screenX, screenY)
        local dx = screenX - self.StartX
        local dy = screenY - self.StartY
        if dx * dx + dy * dy > MinimumClickMovementSquared then
            self.Moved = true
        end
    end,

    OnRelease = function(self)
        if ActiveDragger == self then
            ActiveDragger = false
        end

        if not self.Moved and CurrentMode == "delete" then
            local position = GetWorldPosition(self.WorldView, self.StartX, self.StartY)
            if position then
                local ok, errorMessage = pcall(function()
                    SimCallback({
                        Func = "FafBaseDomainsE2Remove",
                        Args = { Position = position },
                    })
                end)
                if not ok then
                    WARN("Supreme Commander Domain E2: could not submit domain removal: " .. tostring(errorMessage))
                end
            end
        end

        self:Destroy()
    end,

    OnCancel = function(self)
        if ActiveDragger == self then
            ActiveDragger = false
        end
        self:Destroy()
    end,

    OnDestroy = function(self)
        Dragger.OnDestroy(self)
    end,
}

function ShouldConsumeWorldEvent(event)
    return CurrentMode ~= false
        and event ~= nil
        and event.Modifiers ~= nil
        and event.Type == "ButtonPress"
        and event.Modifiers.Left
end

-- v33 Change Activity: the click position picks the domain, Sim flips its state
-- and publishes an upsert, so the border repaints from the sync event.
local function SubmitActivityChange(worldView, mouseX, mouseY)
    local position = GetWorldPosition(worldView, mouseX, mouseY)
    if not position then
        WARN("Supreme Commander Domain E4: click a domain on the map to change its activity")
        return
    end

    local ok, errorMessage = pcall(function()
        SimCallback({
            Func = "FafBaseDomainsE4Activity",
            Args = { Position = position },
        })
    end)
    if not ok then
        WARN("Supreme Commander Domain E4: could not submit activity change: " .. tostring(errorMessage))
    end
end

-- v32 Staff button: the click position picks the domain, the engine attaches
-- the current selection (`addUnitSelection` is a boolean, not a unit table -
-- game_28250974). Sim resolves both through SecureUnits.
local function SubmitStaffAssignment(worldView, mouseX, mouseY)
    local position = GetWorldPosition(worldView, mouseX, mouseY)
    if not position then
        WARN("Supreme Commander Domain E2: click inside a domain on the map to staff it")
        return
    end

    local ok, errorMessage = pcall(function()
        SimCallback({
            Func = "FafBaseDomainsE3Staff",
            Args = { Position = position },
        }, true)
    end)
    if not ok then
        WARN("Supreme Commander Domain E2: could not submit staffing request: " .. tostring(errorMessage))
    else
        LOG("Supreme Commander Domain E3: staffing request submitted for the selected engineers")
    end
end

function HandleWorldViewEvent(worldView, event)
    -- Hover mode only observes the cursor: the event is never consumed, so
    -- selection, orders and camera control keep working normally.
    if event ~= nil and (event.Type == "MouseMotion" or event.Type == "MouseEnter") then
        TrackCursor(worldView, event)
        return false
    end

    if not ShouldConsumeWorldEvent(event) then
        return false
    end

    if CurrentMode == "draw" then
        if ActiveDragger then
            return true
        end

        local startPoint = GetWorldPosition(worldView, event.MouseX, event.MouseY)
        if not startPoint then
            WARN("Supreme Commander Domain E2: start the rectangle on the map")
            return true
        end

        RectangleDragger(worldView, startPoint)
        return true
    elseif CurrentMode == "delete" then
        if ActiveDragger then
            return true
        end

        DeleteClickDragger(worldView, event.MouseX, event.MouseY)
        return true
    elseif CurrentMode == "staff" then
        SubmitStaffAssignment(worldView, event.MouseX, event.MouseY)
        return true
    elseif CurrentMode == "activity" then
        SubmitActivityChange(worldView, event.MouseX, event.MouseY)
        return true
    end

    return false
end

-- Lua 5.0 allows at most 32 upvalues per function. CreateButtons used to touch
-- every panel local at once and crossed that limit, so the whole UI file failed
-- to load with "too many upvalues (limit=32)" and the mod silently did nothing.
-- The work is split into small builders; each one stays far below the limit.
--- v35: FAF windows deliver the wheel through Window:HandleEvent as
--- `WheelRotation` (+/-120 per notch) and call OnMouseWheel with it. Using the
--- stock hook keeps the wheel working only while the cursor is over the panel,
--- so camera zoom keeps working everywhere else.
local function HandlePanelWheelRotation(rotation)
    if not IsFiniteNumber(rotation) or rotation == 0 then
        return
    end

    local notches = math.floor(math.abs(rotation) / WheelNotchRotation)
    if notches < 1 then
        notches = 1
    end
    if notches > PanelWheelNotchLimit then
        notches = PanelWheelNotchLimit
    end

    local step = notches * PanelWheelStep
    if rotation > 0 then
        -- Wheel up shows earlier rows.
        ScrollPanel(-step)
    else
        ScrollPanel(step)
    end
end

local function CreatePanelWindow(parent)
    if not parent or UIUtil.CreateWindowStd == nil then
        WARN("Supreme Commander Domain E2: no window API available; the domain panel was not created")
        return false
    end

    -- CreateWindowStd gives the faction window frame, a draggable title bar, a
    -- pin button that locks the position, and per-player position memory. This
    -- is what makes the panel adaptive: it can be parked anywhere and it comes
    -- back there next session instead of covering another mod's fixed UI.
    local ok, panel = pcall(
        UIUtil.CreateWindowStd,
        parent,
        "Supreme Commander Domains",
        false,   -- icon
        true,    -- pin button locks the position
        false,   -- no config button
        false,   -- size stays adjustable
        false,   -- position starts unlocked
        PanelPreferenceId,
        PanelDefaultLeft,
        PanelDefaultTop,
        PanelDefaultBottom,
        PanelDefaultRight
    )
    if not ok or not panel then
        WARN("Supreme Commander Domain E2: could not create the domain panel: " .. tostring(panel))
        return false
    end

    Panel = panel
    if type(Panel.SetWindowAlpha) == "function" then
        -- The stock frame stays fully opaque; the "slightly translucent" look
        -- comes from our own backdrop, which is drawn over the client area.
        Panel:SetWindowAlpha(1)
    end
    if type(Panel.SetMinimumResize) == "function" then
        Panel:SetMinimumResize(PanelMinimumWidth, PanelCollapsedHeight)
    end

    PanelExpandedHeight = math.max(Panel.Height(), PanelMinimumHeight)
    -- v27: the panel opens collapsed (title, totals, three buttons). The map
    -- stays clear until the player asks for the list by clicking the title bar.
    PanelCollapsed = true

    Panel.OnClose = function(self)
        TogglePanelCollapsed()
    end

    Panel.OnMouseWheel = function(self, rotation)
        HandlePanelWheelRotation(rotation)
    end

    Panel.OnPinCheck = function(self, checked)
        if type(self.SetPositionLock) == "function" then
            self:SetPositionLock(checked)
        end
    end

    return true
end

local function CreatePanelBackdrop(client)
    -- Created before every other child of the client group: MAUI draws siblings
    -- at the same depth in creation order, so this stays behind the content.
    local ok, frame, fill = pcall(function()
        local frame = Bitmap(client)
        frame:SetSolidColor(PanelFrameColor)
        LayoutHelpers.FillParent(frame, client)
        frame:DisableHitTest()

        local fill = Bitmap(client)
        fill:SetSolidColor(PanelBackdropColor)
        fill.Left:Set(function() return client.Left() + 1 end)
        fill.Top:Set(function() return client.Top() + 1 end)
        fill.Right:Set(function() return client.Right() - 1 end)
        fill.Bottom:Set(function() return client.Bottom() - 1 end)
        fill:DisableHitTest()
        return frame, fill
    end)
    if not ok then
        WARN("Supreme Commander Domain E2: panel backdrop is unavailable: " .. tostring(frame))
        return
    end

    PanelFrame = frame
    PanelBackdrop = fill
end

local function CreatePanelTexts(client)
    PanelSummary = UIUtil.CreateText(client, "Domains 0", PanelRowFontSize, UIUtil.bodyFont, true)
    PanelSummary:DisableHitTest()
    LayoutHelpers.AtLeftTopIn(PanelSummary, client, 8, 4)

    PanelJobsLine = UIUtil.CreateText(client, JobsSummaryText, PanelRowFontSize - 1, UIUtil.bodyFont, true)
    PanelJobsLine:DisableHitTest()
    PanelJobsLine:SetColor(PanelColorDim)
    LayoutHelpers.AtLeftTopIn(PanelJobsLine, client, 8, 4 + PanelRowHeight)
end

local function CreatePanelRowsGroup(client)
    PanelRowsGroup = Group(client, "Supreme Commander Domain rows")
    LayoutHelpers.AtLeftTopIn(PanelRowsGroup, client, 6, 4 + PanelRowHeight * 2 + 2)
    PanelRowsGroup:DisableHitTest()
    PanelRowsGroup.Width:Set(function()
        return math.max(client.Width() - 12, 0)
    end)
    PanelRowsGroup.Height:Set(function()
        return math.max(client.Height() - (PanelButtonHeight + 28), 0)
    end)
end

local function CreatePanelButtons(client)
    DrawButton = CreatePanelButton(client, "Draw", 1, function()
        ToggleCreateMode()
    end)
    DeleteButton = CreatePanelButton(client, "Delete", 2, function()
        ToggleDeleteMode()
    end)
    ViewButton = CreatePanelButton(client, "View: all", 3, function()
        CycleViewMode()
    end)
    -- v32: manual staff assignment is back on top of the automatic roster:
    -- select engineers, press Staff, click inside a domain. A second click on a
    -- pinned engineer in that domain releases it again.
    StaffButton = CreatePanelButton(client, "Staff", 4, function()
        ToggleStaffMode()
    end)
    -- v33: cold <-> hot for the domain under the cursor. A cold domain only
    -- remembers what was destroyed; a hot one hires and rebuilds as before.
    ActivityButton = CreatePanelButton(client, "Change Activity", 5, function()
        ToggleActivityMode()
    end)
end

local function EnsurePanelWidthFitsButtons()
    -- A saved panel position from v19/v20 can be narrower than the three button
    -- columns, and CreateWindowStd restores that width. Widen it once, so the
    -- View button is never clipped off the panel.
    local requiredWidth = 8 + 5 * PanelButtonWidth + 4 * PanelButtonGap + 8
    pcall(function()
        if Panel.Width() < requiredWidth then
            Panel.Right:Set(Panel.Left() + requiredWidth)
        end
    end)
end

local function CreateDecorationDriver(parent)
    -- One invisible control drives the decoration pulse. It is created together
    -- with the panel and destroyed with the UI, so the mod never runs frame work
    -- when it has no interface (replays, hidden overlays).
    local frameOk, driver = pcall(function()
        local control = Group(parent, "Supreme Commander Domain decoration driver")
        LayoutHelpers.SetDimensions(control, 1, 1)
        control:DisableHitTest()
        control.OnFrame = function(self, delta)
            AnimateVisuals(delta)
        end
        return control
    end)
    if frameOk then
        FrameDriver = driver
    else
        WARN("Supreme Commander Domain E2: decoration pulse is unavailable: " .. tostring(driver))
    end
end

function CreateButtons(parent)
    if ActiveDragger then
        CancelActiveDragger()
    end

    if Panel then
        pcall(function()
            Panel:Destroy()
        end)
        Panel = false
    end

    PanelRows = {}
    PanelActions = {}
    PanelRowsGroup = false
    PanelSummary = false
    PanelJobsLine = false
    PanelFrame = false
    PanelBackdrop = false
    PanelScroll = 0
    PanelRenderedCapacity = 0
    PanelRenderedCount = -1
    CurrentMode = false

    if not CreatePanelWindow(parent) then
        return
    end

    local client = Panel.ClientGroup
    if not client then
        WARN("Supreme Commander Domain E2: domain panel has no client group")
        return
    end

    CreatePanelBackdrop(client)
    CreatePanelTexts(client)
    CreatePanelRowsGroup(client)
    CreatePanelButtons(client)
    EnsurePanelWidthFitsButtons()
    CreateDecorationDriver(parent)

    RefreshButtons()
    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    end
    ApplyCollapsedState()
    RenderPanel()
end

function SetOverlayHidden(hidden)
    if hidden then
        if ActiveDragger then
            CancelActiveDragger()
        end
        CurrentMode = false
        RefreshButtons()
    end

    if Panel then
        if hidden then
            Panel:Hide()
        else
            Panel:Show()
        end
    end
end

function OnUIDestroyed()
    if ActiveDragger then
        CancelActiveDragger()
    end

    local ids = {}
    for id in pairs(Visuals) do
        table.insert(ids, id)
    end
    for _, id in pairs(ids) do
        DestroyVisual(id)
    end

    if FrameDriver then
        pcall(function()
            FrameDriver:Destroy()
        end)
        FrameDriver = false
    end

    if Panel then
        pcall(function()
            Panel:Destroy()
        end)
        Panel = false
    end

    CurrentMode = false
    PanelRowsGroup = false
    -- The backdrop bitmaps are children of the client group, so destroying the
    -- window disposes of them; the references only have to be released.
    PanelFrame = false
    PanelBackdrop = false
    PanelSummary = false
    PanelJobsLine = false
    PanelRows = {}
    PanelActions = {}
    PanelCollapsed = false
    PanelExpandedHeight = false
    PanelScroll = 0
    PanelRenderedCapacity = 0
    PanelRenderedCount = -1
    DomainState = {}
    JobsSummaryText = "no scan data yet"
    DrawButton = false
    DeleteButton = false
    ViewButton = false
    LastCursorPosition = false
    LastCursorScreenX = false
    LastCursorScreenY = false
    AnimationClock = 0
    AnimationFrame = 0
end
