-- Local UI renderer and input modes for rectangular domains and E3 staffing.
-- Domain ownership and engineer membership remain Sim-owned.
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
local CurrentMode = false -- false, "draw", "delete", or "staff"
local ActiveDragger = false
local ControlsGroup = false
local DrawButton = false
local DeleteButton = false
local StaffButton = false
local JobsRows = {}
local JobsLines = false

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
end

-- Jobs snapshots contain all armies; ownership comes from the upsert stream.
-- The four cumulative counters are global Sim metrics, not per-army counters.
local function UpdateJobsLines(event)
    local metrics = type(event.Metrics) == "table" and event.Metrics or {}
    local function Counter(value)
        if IsFiniteNumber(value) and value >= 0 then
            return value
        end
        return 0
    end

    local lines = {
        "Jobs global: Assigned " .. Counter(metrics.Assigned)
            .. "  Completed " .. Counter(metrics.Completed)
            .. "  Escalations " .. Counter(metrics.Escalations)
            .. "  BudgetHits " .. Counter(metrics.BudgetHits)
            .. "  ExtRepair " .. Counter(metrics.ExternalRepair)
            .. "  Rejects " .. Counter(metrics.Rejects),
    }
    local domains = {}
    local focusArmy = GetFocusArmy()
    if type(event.Domains) == "table" then
        for _, domain in pairs(event.Domains) do
            if type(domain) == "table" and IsFiniteNumber(domain.Id) then
                local visual = Visuals[domain.Id]
                if visual and visual.Owner == focusArmy then
                    table.insert(domains, domain)
                end
            end
        end
    end
    table.sort(domains, function(a, b) return a.Id < b.Id end)
    for _, domain in ipairs(domains) do
        local repair, rebuild, assist = 0, 0, 0
        local anchor = false
        if type(domain.Jobs) == "table" then
            for _, job in pairs(domain.Jobs) do
                if type(job) == "table" then
                    if job.Kind == "repair" then
                        repair = repair + 1
                    elseif job.Kind == "rebuild" then
                        rebuild = rebuild + 1
                    elseif job.Kind == "assist" then
                        assist = assist + 1
                    end
                    if job.Anchor then
                        anchor = true
                    end
                end
            end
        end
        local workerCap = (IsFiniteNumber(domain.JobWorkerCap) and domain.JobWorkerCap > 0)
            and math.floor(domain.JobWorkerCap)
            or 6
        table.insert(lines, "Domain " .. tostring(domain.Id)
            .. ": repair " .. repair .. "  rebuild " .. rebuild .. "  assist " .. assist
            .. "  workers " .. Counter(domain.JobWorkers) .. "/" .. tostring(workerCap)
            .. "  anchor " .. (anchor and "yes" or "no"))
    end
    JobsLines = lines
end

local function RenderJobsLines()
    for _, row in pairs(JobsRows) do
        row:Destroy()
    end
    JobsRows = {}
    if not ControlsGroup or not JobsLines then
        return
    end

    for index, line in ipairs(JobsLines) do
        local row = UIUtil.CreateText(ControlsGroup, line, 12, UIUtil.bodyFont, true)
        row:DisableHitTest()
        LayoutHelpers.AtLeftBottomIn(row, ControlsGroup, 80, 405 + (table.getn(JobsLines) - index) * 15)
        LayoutHelpers.DepthOverParent(row, ControlsGroup, 1)
        table.insert(JobsRows, row)
    end
end

function ProcessSync(events)
    if type(events) ~= "table" then
        return
    end

    local jobsEvent = false
    for _, event in ipairs(events) do
        if type(event) == "table" and event.Action == "upsert" then
            CreateVisual(event.Domain)
        elseif type(event) == "table" and event.Action == "staff" then
            local visual = Visuals[event.Id]
            if visual and IsFiniteNumber(event.Count) and event.Count >= 0 then
                visual.StaffCount = event.Count
                LOG(string.format(
                    "Supreme Commander Domain E2: domain %s staffing synced (%d engineers)",
                    tostring(event.Id),
                    event.Count
                ))
            end
        elseif type(event) == "table" and event.Action == "remove" then
            DestroyVisual(event.Id)
        elseif type(event) == "table" and event.Action == "jobs" then
            jobsEvent = event
        end
    end
    if jobsEvent then
        UpdateJobsLines(jobsEvent)
        RenderJobsLines()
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
        LOG("Supreme Commander Domain E3: staffing mode enabled; left-click your domain to add/release selected engineers")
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

function ToggleStaffMode()
    if CurrentMode == "staff" then
        SetMode(false)
    else
        SetMode("staff")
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
        elseif not self.Moved and CurrentMode == "staff" then
            local position = GetWorldPosition(self.WorldView, self.StartX, self.StartY)
            local selection = GetSelectedUnits()
            if not position then
                WARN("Supreme Commander Domain E3: click inside a domain on the map")
            elseif type(selection) ~= "table" or table.getn(selection) == 0 then
                WARN("Supreme Commander Domain E3: select one or more engineers before staffing a domain")
            else
                local ok, errorMessage = pcall(function()
                    -- FAF's SimCallback second argument is the boolean
                    -- addUnitSelection flag (lua/userInit.lua): passing true
                    -- makes the engine attach the current selection, which Sim
                    -- receives as the callback's second parameter. Passing the
                    -- unit table itself fails with "boolean expected but got
                    -- table" (seen in game_28250974 on FAF 3841).
                    SimCallback({
                        Func = "FafBaseDomainsE3Staff",
                        Args = { Position = position },
                    }, true)
                end)
                if not ok then
                    WARN("Supreme Commander Domain E3: could not submit staffing request: " .. tostring(errorMessage))
                else
                    LOG("Supreme Commander Domain E3: staffing request submitted; waiting for Sim sync")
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
    elseif CurrentMode == "delete" or CurrentMode == "staff" then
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

    if ControlsGroup then
        pcall(function()
            ControlsGroup:Destroy()
        end)
    end

    JobsRows = {}
    CurrentMode = false
    ControlsGroup = Group(parent, "Supreme Commander Domain E2 controls")
    LayoutHelpers.FillParent(ControlsGroup, parent)
    ControlsGroup:DisableHitTest()
    ControlsGroup.Depth:Set(GetFrame(0):GetTopmostDepth() + 20)

    StaffButton = UIUtil.CreateButtonStd(
        ControlsGroup,
        "/game/medium-btn/medium",
        "Staff",
        10
    )
    LayoutHelpers.SetDimensions(StaffButton, 64, 42)
    LayoutHelpers.AtLeftBottomIn(StaffButton, ControlsGroup, 8, 346)
    LayoutHelpers.DepthOverParent(StaffButton, ControlsGroup, 1)
    StaffButton.OnClick = function()
        ToggleStaffMode()
    end

    DrawButton = UIUtil.CreateButtonStd(
        ControlsGroup,
        "/game/medium-btn/medium",
        "Draw",
        10
    )
    LayoutHelpers.SetDimensions(DrawButton, 64, 42)
    -- Lift the stack slightly so it clears the selected-unit panel.
    LayoutHelpers.AtLeftBottomIn(DrawButton, ControlsGroup, 8, 287)
    LayoutHelpers.DepthOverParent(DrawButton, ControlsGroup, 1)
    DrawButton.OnClick = function()
        ToggleCreateMode()
    end

    DeleteButton = UIUtil.CreateButtonStd(
        ControlsGroup,
        "/game/medium-btn/medium",
        "Delete",
        10
    )
    LayoutHelpers.SetDimensions(DeleteButton, 64, 42)
    LayoutHelpers.AtLeftBottomIn(DeleteButton, ControlsGroup, 8, 228)
    LayoutHelpers.DepthOverParent(DeleteButton, ControlsGroup, 1)
    DeleteButton.OnClick = function()
        ToggleDeleteMode()
    end

    RefreshButtons()
    RenderJobsLines()
end

function SetOverlayHidden(hidden)
    if hidden then
        if ActiveDragger then
            CancelActiveDragger()
        end
        CurrentMode = false
        RefreshButtons()
    end

    if ControlsGroup then
        if hidden then
            ControlsGroup:Hide()
        else
            ControlsGroup:Show()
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

    CurrentMode = false
    ControlsGroup = false
    DrawButton = false
    DeleteButton = false
    StaffButton = false
    JobsRows = {}
    JobsLines = false
end
