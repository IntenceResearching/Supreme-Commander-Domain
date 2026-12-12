-- Local UI renderer and input modes for rectangular domains.
-- Domain ownership and engineer membership remain Sim-owned and automatic:
-- the UI exposes Draw, Delete and a three-state view mode (all / none /
-- cursor-hover), the Sim keeps the roster filled.
local Dragger = import("/lua/maui/dragger.lua").Dragger
local DraggerInit = Dragger.__init
local Group = import("/lua/maui/group.lua").Group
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
local BoundaryThickness = 0.25
local PreviewThickness = 0.35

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
local PanelRowsGroup = false
local PanelSummary = false
local PanelJobsLine = false
local PanelRows = {}
local PanelActions = {}
local PanelCollapsed = false
local PanelExpandedHeight = false
local DomainState = {}       -- domain id -> merged upsert/staff/jobs state
local JobsSummaryText = "no scan data yet"
local DrawButton = false
local DeleteButton = false
local ViewButton = false
local LastCursorPosition = false
local LastCursorScreenX = false
local LastCursorScreenY = false

-- Forward declaration: CreateVisual runs before the view-mode section below and
-- must re-apply the current mode to the shapes it just created.
local ApplyVisualVisibility = false

local PanelPreferenceId = "supreme_commander_domain_panel"
local PanelDefaultLeft = 10
local PanelDefaultTop = 200
local PanelDefaultRight = 344
local PanelDefaultBottom = 540
local PanelRowHeight = 15
local PanelRowFontSize = 11
local PanelRowLimit = 32
local PanelCollapsedHeight = 96
local PanelMinimumHeight = 150
local PanelButtonWidth = 100
local PanelButtonHeight = 26
local PanelButtonGap = 6
local PanelMinimumWidth = 330

-- v21 view modes: which domains are drawn in the world at all.
--   "all"   - every synced domain (previous behaviour)
--   "none"  - no borders and no beacons, the panel stays untouched
--   "hover" - only the domain whose walls contain the mouse cursor
local ViewModePreferenceId = "supreme_commander_domain_view"
local ViewModeOrder = { "all", "none", "hover" }
local ViewModeLabels = { all = "all", none = "none", hover = "cursor" }
local ViewMode = "all"
local PanelColorNormal = "ffe3e3e3"
local PanelColorDim = "ffb9b9b9"
local PanelColorWarn = "ffffd479"
local PanelColorAlarm = "ffff8a7a"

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
    SetControlHidden(visual.Marker, hidden)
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

    local visual = {
        Shapes = {},
        Marker = false,
        StaffCount = IsFiniteNumber(domain.StaffCount) and domain.StaffCount or 0,
        Owner = domain.Owner,
        Polygon = CopyPolygon(domain.Polygon),
        Hidden = false,
    }
    Visuals[domain.Id] = visual
    local color = GetOwnerColor(domain.Owner)

    for viewName, view in pairs(WorldViewManager.GetWorldViews()) do
        if view and viewName ~= "MiniMap" then
            local ok, errorMessage = pcall(function()
                DrawPolygonLines(view, domain.Polygon, color, BoundaryThickness, visual.Shapes)
            end)

            if not ok then
                WARN("Supreme Commander Domain E2: could not draw polygon boundary: " .. tostring(errorMessage))
            end
        end
    end

    visual.Marker = CreateAssistMarker(GetPolygonCenter(domain.Polygon))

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

local function RenderPanel()
    local ids, showOthers = GetPanelDomainIds()
    local count = table.getn(ids)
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
        PanelSummary:SetText(summary)
    end

    if PanelJobsLine then
        PanelJobsLine:SetText(JobsSummaryText)
    end

    if not PanelRowsGroup then
        return
    end

    local shown = count
    if shown > PanelRowLimit then
        shown = PanelRowLimit
    end

    if shown == 0 then
        local row = GetPanelRow(1)
        if row then
            row:SetText("no domains yet - press Draw, then drag two corners")
            row:SetColor(PanelColorDim)
            row:Show()
        end
        shown = 1
    else
        for index = 1, shown do
            local state = DomainState[ids[index]]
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
    local hoveredId = false
    if ViewMode == "hover" and IsValidPosition(cursorPosition) then
        for id, visual in pairs(Visuals) do
            if visual.Polygon and PolygonContainsPosition(visual.Polygon, cursorPosition) then
                hoveredId = id
                break
            end
        end
    end

    for id, visual in pairs(Visuals) do
        if ViewMode == "none" then
            SetVisualHidden(visual, true)
        elseif ViewMode == "hover" then
            SetVisualHidden(visual, id ~= hoveredId)
        else
            SetVisualHidden(visual, false)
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
    if ViewMode ~= "hover" then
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
    if ViewMode ~= "hover" or not ApplyVisualVisibility then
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
    end

    return false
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
    CurrentMode = false

    if not parent or UIUtil.CreateWindowStd == nil then
        WARN("Supreme Commander Domain E2: no window API available; the domain panel was not created")
        return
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
        return
    end

    Panel = panel
    if type(Panel.SetWindowAlpha) == "function" then
        -- Only the frame becomes translucent: text and buttons stay readable.
        Panel:SetWindowAlpha(0.82)
    end
    if type(Panel.SetMinimumResize) == "function" then
        Panel:SetMinimumResize(PanelMinimumWidth, PanelCollapsedHeight)
    end

    PanelExpandedHeight = math.max(Panel.Height(), PanelMinimumHeight)
    PanelCollapsed = false

    Panel.OnClose = function(self)
        TogglePanelCollapsed()
    end

    Panel.OnPinCheck = function(self, checked)
        if type(self.SetPositionLock) == "function" then
            self:SetPositionLock(checked)
        end
    end

    local client = Panel.ClientGroup
    if not client then
        WARN("Supreme Commander Domain E2: domain panel has no client group")
        return
    end

    PanelSummary = UIUtil.CreateText(client, "Domains 0", PanelRowFontSize, UIUtil.bodyFont, true)
    PanelSummary:DisableHitTest()
    LayoutHelpers.AtLeftTopIn(PanelSummary, client, 8, 4)

    PanelJobsLine = UIUtil.CreateText(client, JobsSummaryText, PanelRowFontSize - 1, UIUtil.bodyFont, true)
    PanelJobsLine:DisableHitTest()
    PanelJobsLine:SetColor(PanelColorDim)
    LayoutHelpers.AtLeftTopIn(PanelJobsLine, client, 8, 4 + PanelRowHeight)

    PanelRowsGroup = Group(client, "Supreme Commander Domain rows")
    LayoutHelpers.AtLeftTopIn(PanelRowsGroup, client, 6, 4 + PanelRowHeight * 2 + 2)
    PanelRowsGroup:DisableHitTest()
    PanelRowsGroup.Width:Set(function()
        return math.max(client.Width() - 12, 0)
    end)
    PanelRowsGroup.Height:Set(function()
        return math.max(client.Height() - (PanelButtonHeight + 28), 0)
    end)

    DrawButton = CreatePanelButton(client, "Draw", 1, function()
        ToggleCreateMode()
    end)
    DeleteButton = CreatePanelButton(client, "Delete", 2, function()
        ToggleDeleteMode()
    end)
    ViewButton = CreatePanelButton(client, "View: all", 3, function()
        CycleViewMode()
    end)

    -- A saved panel position from v19/v20 can be narrower than the three button
    -- columns, and CreateWindowStd restores that width. Widen it once, so the
    -- View button is never clipped off the panel.
    local requiredWidth = 8 + 3 * PanelButtonWidth + 2 * PanelButtonGap + 8
    pcall(function()
        if Panel.Width() < requiredWidth then
            Panel.Right:Set(Panel.Left() + requiredWidth)
        end
    end)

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

    if Panel then
        pcall(function()
            Panel:Destroy()
        end)
        Panel = false
    end

    CurrentMode = false
    PanelRowsGroup = false
    PanelSummary = false
    PanelJobsLine = false
    PanelRows = {}
    PanelActions = {}
    PanelCollapsed = false
    PanelExpandedHeight = false
    DomainState = {}
    JobsSummaryText = "no scan data yet"
    DrawButton = false
    DeleteButton = false
    ViewButton = false
    LastCursorPosition = false
    LastCursorScreenX = false
    LastCursorScreenY = false
end
