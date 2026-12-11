-- Shared Sim-side domain state: rectangular boundaries, an explicit E3 roster,
-- a narrowly gated one-shot move for explicitly selected free engineers, and
-- tier-prioritised auto-recruit for domains without explicit staff. Repair and
-- build jobs are not implemented; blueprint-driven task capability gates for
-- them are exposed at the bottom of this file.
local SimUtils = import("/lua/SimUtils.lua")

local Domains = {}
local EngineerDomainByUnit = {}
local DomainMoveByUnit = {}
local NextDomainId = 1

local MaximumDomains = 32
local MaximumDomainsPerArmy = 8
local RectangleVertexCount = 4
local MinimumRectangleSideLength = 1
local MinimumRectangleArea = 16
local MinimumVertexSpacingSquared = 0.0625
-- A unit within this squared 2D distance of a move target counts as already
-- standing at it and does not receive a redundant order.
local MoveTargetArriveDistanceSquared = 1.0
local BoundaryTolerance = 0.01
-- FAF's shared command mapping uses commandType 2 for a normal Move order.
local MoveCommandType = 2
local MoveTargetTolerance = 0.05
-- Auto-recruit fills a domain up to this many members while it has no
-- explicit (manually assigned) staff, preferring the highest tech tier.
local AutoRecruitTarget = 3

-- E4 job engine (JOBS.md): structure repair / rebuild / assist. Every piece of
-- job work runs on the RosterTick cadence (RosterTickIntervalTicks), never per
-- tick, and each bound below exists so mod-side cost stays fixed no matter how
-- much a player builds: one structure enumeration per owner per tick, O(4) AABB
-- bounds checks, a per-domain state budget, capped jobs and a capped journal.
local RepairHealthThreshold = 0.95  -- structures below this hp ratio get a repair job
local JobWorkerCap = 6              -- job workers per domain (independent of AutoRecruitTarget)
local MaxRebuildJobsPerDomain = 6   -- rebuild slots inside MaxJobsPerDomain so repair always has room
local MaxWorkersPerJob = 4          -- escalation ceiling per job
local EscalationWindowTicks = 500   -- stall window (job ticks) before +1 worker
local WorkerArriveRadiusSq = 100    -- worker counts as "started" within 10 m of the target
local JobTickBudget = 8             -- max job state transitions per domain per tick
local MaxJobsPerDomain = 12         -- hard cap on simultaneous jobs per domain
local ModJournalCap = 64            -- rebuild-journal entries (FIFO, bounded memory)
local JobCompletionPolicy = "centre" -- after a job: "idle" or "centre" (walk home)

-- Engine-registered commands (Issue*, unit methods) report type "cfunction" in
-- the FA Lua fork (see FAF lua/system/class.lua: "function" or "cfunction"),
-- so every availability check must accept both, or all orders are rejected.
local function IsEngineFunction(value)
    local valueType = type(value)
    return valueType == "function" or valueType == "cfunction"
end

-- FAF's Lua runtime does not expose math.huge; this generous limit also rejects infinities.
local MaximumFiniteInput = 1000000000

local function IsFiniteNumber(value)
    return type(value) == "number"
        and value == value
        and value >= -MaximumFiniteInput
        and value <= MaximumFiniteInput
end

local function GetRequestingArmy()
    local army = SimUtils.GetCurrentCommandSourceArmy()
    if not IsFiniteNumber(army) or army < 1 or army ~= math.floor(army) then
        return false
    end

    if not OkayToMessWithArmy(army) then
        return false
    end

    return army
end

local function ReadPosition(data)
    if type(data) ~= "table" or type(data.Position) ~= "table" then
        return false
    end

    local x = data.Position[1]
    local z = data.Position[3]
    if not IsFiniteNumber(x) or not IsFiniteNumber(z) then
        return false
    end

    local mapSizeX, mapSizeZ = GetMapSize()
    if not IsFiniteNumber(mapSizeX) or not IsFiniteNumber(mapSizeZ)
        or x < 0 or x > mapSizeX or z < 0 or z > mapSizeZ
    then
        return false
    end

    local surface = GetSurfaceHeight(x, z)
    if not IsFiniteNumber(surface) then
        return false
    end

    return { x, surface + 0.25, z }
end

local function DistanceSquared2D(a, b)
    local dx = a[1] - b[1]
    local dz = a[3] - b[3]
    return dx * dx + dz * dz
end

local function IsAxisAlignedRectangle(points)
    if type(points) ~= "table" or table.getn(points) ~= RectangleVertexCount then
        return false
    end

    local minX = false
    local maxX = false
    local minZ = false
    local maxZ = false

    for index = 1, RectangleVertexCount do
        local point = points[index]
        if type(point) ~= "table"
            or not IsFiniteNumber(point[1])
            or not IsFiniteNumber(point[3])
        then
            return false
        end

        local x = point[1]
        local z = point[3]
        if not minX or x < minX then
            minX = x
        end
        if not maxX or x > maxX then
            maxX = x
        end
        if not minZ or z < minZ then
            minZ = z
        end
        if not maxZ or z > maxZ then
            maxZ = z
        end
    end

    if maxX - minX < MinimumRectangleSideLength
        or maxZ - minZ < MinimumRectangleSideLength
    then
        return false
    end

    local seenCorners = {}
    for index = 1, RectangleVertexCount do
        local point = points[index]
        local x = point[1]
        local z = point[3]
        local isMinX = x == minX
        local isMaxX = x == maxX
        local isMinZ = z == minZ
        local isMaxZ = z == maxZ

        if not (isMinX or isMaxX) or not (isMinZ or isMaxZ) then
            return false
        end

        local corner = (isMaxX and 2 or 0) + (isMaxZ and 1 or 0)
        if seenCorners[corner] then
            return false
        end
        seenCorners[corner] = true
    end

    return seenCorners[0] and seenCorners[1] and seenCorners[2] and seenCorners[3]
end

local function Orientation(a, b, c)
    return (b[1] - a[1]) * (c[3] - a[3])
        - (b[3] - a[3]) * (c[1] - a[1])
end

local function IsPointOnSegment(point, a, b)
    if math.abs(Orientation(a, b, point)) > BoundaryTolerance then
        return false
    end

    return point[1] >= math.min(a[1], b[1]) - BoundaryTolerance
        and point[1] <= math.max(a[1], b[1]) + BoundaryTolerance
        and point[3] >= math.min(a[3], b[3]) - BoundaryTolerance
        and point[3] <= math.max(a[3], b[3]) + BoundaryTolerance
end

local function SegmentsIntersect(a, b, c, d)
    local abC = Orientation(a, b, c)
    local abD = Orientation(a, b, d)
    local cdA = Orientation(c, d, a)
    local cdB = Orientation(c, d, b)

    local abCrosses = (abC > BoundaryTolerance and abD < -BoundaryTolerance)
        or (abC < -BoundaryTolerance and abD > BoundaryTolerance)
    local cdCrosses = (cdA > BoundaryTolerance and cdB < -BoundaryTolerance)
        or (cdA < -BoundaryTolerance and cdB > BoundaryTolerance)

    if abCrosses and cdCrosses then
        return true
    end

    return (math.abs(abC) <= BoundaryTolerance and IsPointOnSegment(c, a, b))
        or (math.abs(abD) <= BoundaryTolerance and IsPointOnSegment(d, a, b))
        or (math.abs(cdA) <= BoundaryTolerance and IsPointOnSegment(a, c, d))
        or (math.abs(cdB) <= BoundaryTolerance and IsPointOnSegment(b, c, d))
end

local function GetSignedArea(polygon)
    local twiceArea = 0
    local count = table.getn(polygon)

    for index = 1, count do
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        local current = polygon[index]
        local following = polygon[nextIndex]
        twiceArea = twiceArea + current[1] * following[3] - following[1] * current[3]
    end

    return twiceArea * 0.5
end

local function IsSimplePolygon(polygon)
    local count = table.getn(polygon)

    for index = 1, count do
        local previousIndex = index - 1
        if previousIndex < 1 then
            previousIndex = count
        end
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        local previous = polygon[previousIndex]
        local current = polygon[index]
        local following = polygon[nextIndex]
        local previousX = previous[1] - current[1]
        local previousZ = previous[3] - current[3]
        local followingX = following[1] - current[1]
        local followingZ = following[3] - current[3]
        local directionsOverlap = previousX * followingX + previousZ * followingZ

        if math.abs(Orientation(previous, current, following)) <= BoundaryTolerance
            and directionsOverlap > BoundaryTolerance
        then
            return false
        end
    end

    for firstIndex = 1, count do
        local firstNext = firstIndex + 1
        if firstNext > count then
            firstNext = 1
        end

        for secondIndex = firstIndex + 1, count do
            local secondNext = secondIndex + 1
            if secondNext > count then
                secondNext = 1
            end

            local areAdjacent = firstIndex == secondIndex
                or firstNext == secondIndex
                or secondNext == firstIndex

            if not areAdjacent and SegmentsIntersect(
                polygon[firstIndex],
                polygon[firstNext],
                polygon[secondIndex],
                polygon[secondNext]
            ) then
                return false
            end
        end
    end

    return true
end

local function ReadRectangle(data)
    if type(data) ~= "table" or type(data.Polygon) ~= "table" then
        return false
    end

    local rawCount = table.getn(data.Polygon)
    if rawCount ~= RectangleVertexCount or not IsAxisAlignedRectangle(data.Polygon) then
        return false
    end

    local mapSizeX, mapSizeZ = GetMapSize()
    if not IsFiniteNumber(mapSizeX) or not IsFiniteNumber(mapSizeZ) then
        return false
    end

    local polygon = {}
    for index = 1, rawCount do
        local point = data.Polygon[index]
        if type(point) ~= "table" then
            return false
        end

        local x = point[1]
        local z = point[3]
        if not IsFiniteNumber(x) or not IsFiniteNumber(z)
            or x < 0 or x > mapSizeX or z < 0 or z > mapSizeZ
        then
            return false
        end

        local surface = GetSurfaceHeight(x, z)
        if not IsFiniteNumber(surface) then
            return false
        end

        local normalizedPoint = { x, surface + 0.25, z }
        local previous = polygon[table.getn(polygon)]
        if not previous or DistanceSquared2D(previous, normalizedPoint) >= MinimumVertexSpacingSquared then
            table.insert(polygon, normalizedPoint)
        end
    end

    local count = table.getn(polygon)
    if count >= 3 and DistanceSquared2D(polygon[1], polygon[count]) < MinimumVertexSpacingSquared then
        -- Keep the sequence dense so table.getn is well-defined in FAF Lua.
        local trimmedPolygon = {}
        for index = 1, count - 1 do
            table.insert(trimmedPolygon, polygon[index])
        end
        polygon = trimmedPolygon
        count = count - 1
    end

    if count ~= RectangleVertexCount then
        return false
    end

    local area = GetSignedArea(polygon)
    if math.abs(area) < MinimumRectangleArea or not IsSimplePolygon(polygon) then
        return false
    end

    return polygon, math.abs(area)
end

local function CountDomains(owner)
    local total = 0
    local owned = 0

    for _, domain in pairs(Domains) do
        total = total + 1
        if domain.Owner == owner then
            owned = owned + 1
        end
    end

    return total, owned
end

local function CountMembers(domain)
    local count = 0
    for _ in pairs(domain.Members or {}) do
        count = count + 1
    end
    return count
end

local function IsAutoRecruitAllowed(domain)
    -- PLAN: explicit (manually assigned) staff separates manual intent from
    -- auto-recruit; auto-fill runs only while no explicit member remains.
    return next(domain.ExplicitMembers or {}) == nil
end

local function Publish(event)
    if not Sync.FafBaseDomainsE2 then
        Sync.FafBaseDomainsE2 = {}
    end

    table.insert(Sync.FafBaseDomainsE2, event)
end

local function PublishUpsert(domain)
    local polygon = {}
    for index = 1, table.getn(domain.Polygon) do
        local point = domain.Polygon[index]
        table.insert(polygon, { point[1], point[2], point[3] })
    end

    Publish({
        Action = "upsert",
        Domain = {
            Id = domain.Id,
            Owner = domain.Owner,
            Polygon = polygon,
            StaffCount = CountMembers(domain),
        },
    })
end

local function PublishStaff(domain)
    Publish({
        Action = "staff",
        Id = domain.Id,
        Count = CountMembers(domain),
    })
end

local function IsMoveCommand(command)
    return type(command) == "table"
        and command.commandType == MoveCommandType
        and IsFiniteNumber(command.x)
        and IsFiniteNumber(command.z)
end

local function IsMoveTargetCommand(command, position)
    return IsMoveCommand(command)
        and math.abs(command.x - position[1]) <= MoveTargetTolerance
        and math.abs(command.z - position[3]) <= MoveTargetTolerance
end

local function IsTrackedMoveCommand(command, record)
    return record.Token ~= nil
        and IsMoveTargetCommand(command, record.Position)
        and command._c_object == record.Token
end

local function ReadUnitCommandQueue(unit)
    local ok, queue = pcall(function()
        return unit:GetCommandQueue()
    end)
    if not ok or type(queue) ~= "table" then
        return false
    end

    return queue
end

local function HasTrackedMove(unit)
    return DomainMoveByUnit[unit] ~= nil
end

local function CancelOwnedMove(domainId, unit)
    local record = DomainMoveByUnit[unit]
    if not record or record.DomainId ~= domainId then
        return true
    end

    local queue = ReadUnitCommandQueue(unit)
    if not queue then
        DomainMoveByUnit[unit] = nil
        WARN(string.format(
            "Supreme Commander Domain E3: could not inspect unit %s command queue; leaving orders unchanged",
            tostring(unit.EntityId or "unknown")
        ))
        return false
    end

    local queueCount = table.getn(queue)
    local tokenPresent = false
    for index = 1, queueCount do
        local command = queue[index]
        if command and command._c_object == record.Token then
            tokenPresent = true
            break
        end
    end

    if not tokenPresent then
        -- The order completed or another command replaced it. Do not clear the
        -- unit's current queue just because our old tracking record remains.
        DomainMoveByUnit[unit] = nil
        return true
    end

    if queueCount == 1 and IsTrackedMoveCommand(queue[1], record) then
        if IsEngineFunction(IssueClearCommands) then
            local ok, errorMessage = pcall(IssueClearCommands, { unit })
            DomainMoveByUnit[unit] = nil
            if ok then
                return true
            end

            WARN("Supreme Commander Domain E3: could not clear the sole tracked domain move: " .. tostring(errorMessage))
            return false
        end

        DomainMoveByUnit[unit] = nil
        WARN("Supreme Commander Domain E3: IssueClearCommands is unavailable; preserving the tracked move")
        return false
    end

    -- IssueClearCommands would also erase unrelated player orders here.
    DomainMoveByUnit[unit] = nil
    WARN(string.format(
        "Supreme Commander Domain E3: preserved unit %s queue because the domain move is not its sole unchanged command",
        tostring(unit.EntityId or "unknown")
    ))
    return false
end

local function PruneTrackedMoves()
    for unit, record in pairs(DomainMoveByUnit) do
        local ok, valid = pcall(function()
            return IsEntity(unit) and not unit.Dead and unit.Army == record.Owner
        end)
        if not ok or not valid then
            DomainMoveByUnit[unit] = nil
        else
            local queue = ReadUnitCommandQueue(unit)
            if queue then
                local found = false
                for index = 1, table.getn(queue) do
                    if IsTrackedMoveCommand(queue[index], record) then
                        found = true
                        break
                    end
                end
                if not found then
                    DomainMoveByUnit[unit] = nil
                end
            end
        end
    end
end

local function HasTrackedMoves()
    return next(DomainMoveByUnit) ~= nil
end

local RosterMonitorActive = false

local function HasStaff()
    for _, domain in pairs(Domains) do
        if next(domain.Members) then
            return true
        end
    end

    return false
end

local function PruneStaleMembers()
    local changedDomains = {}

    for _, domain in pairs(Domains) do
        for unit in pairs(domain.Members) do
            local ok, valid = pcall(function()
                return IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            end)
            if not ok or not valid then
                domain.Members[unit] = nil
                domain.ExplicitMembers[unit] = nil
                domain.AutoExcluded[unit] = nil
                if EngineerDomainByUnit[unit] == domain.Id then
                    EngineerDomainByUnit[unit] = nil
                end
                changedDomains[domain.Id] = domain
            end
        end
    end

    for _, domain in pairs(changedDomains) do
        PublishStaff(domain)
    end
end

local function MonitorRoster()
    while RosterMonitorActive do
        WaitTicks(50)
        RosterTick()
        -- The monitor stays alive while any domain exists so auto-recruit can
        -- top up after later deaths or newly freed engineers; it stops once
        -- every domain is gone and no tracked move remains.
        if next(Domains) == nil and not HasTrackedMoves() then
            RosterMonitorActive = false
        end
    end
end

local function EnsureRosterMonitor()
    if not RosterMonitorActive then
        RosterMonitorActive = true
        ForkThread(MonitorRoster)
    end
end

function Create(data)
    local owner = GetRequestingArmy()
    if not owner then
        return
    end

    local polygon, area = ReadRectangle(data)
    if not polygon or not area then
        LOG(string.format("Supreme Commander Domain E2: rejected invalid rectangle from army %d", owner))
        return
    end

    local total, owned = CountDomains(owner)
    if total >= MaximumDomains or owned >= MaximumDomainsPerArmy then
        LOG(string.format(
            "Supreme Commander Domain E2: creation limit reached (army %d)",
            owner
        ))
        return
    end

    -- Precomputed axis-aligned bounds: domains are validated rectangles, so
    -- the AABB is exact and structure containment checks cost four compares.
    local minX = MaximumFiniteInput
    local maxX = -MaximumFiniteInput
    local minZ = MaximumFiniteInput
    local maxZ = -MaximumFiniteInput
    for index = 1, table.getn(polygon) do
        local point = polygon[index]
        if point[1] < minX then minX = point[1] end
        if point[1] > maxX then maxX = point[1] end
        if point[3] < minZ then minZ = point[3] end
        if point[3] > maxZ then maxZ = point[3] end
    end

    local domain = {
        Id = NextDomainId,
        Owner = owner,
        Polygon = polygon,
        Area = area,
        Members = {},
        ExplicitMembers = {},
        AutoExcluded = {},
        Jobs = {},                  -- key -> job record (E4)
        Structures = {},            -- unit -> snapshot record (E4)
        IgnoredStructures = {},     -- external builds we deliberately skip
        JobWorkersCount = 0,        -- sum of workers across this domain's jobs
        Bounds = { MinX = minX, MaxX = maxX, MinZ = minZ, MaxZ = maxZ },
    }
    NextDomainId = NextDomainId + 1
    Domains[domain.Id] = domain

    PublishUpsert(domain)
    LOG(string.format(
        "Supreme Commander Domain E2: created rectangular domain %d for army %d (%d vertices)",
        domain.Id,
        owner,
        table.getn(polygon)
    ))
    AutoRecruitTick()
    EnsureRosterMonitor()
end

local function IsPointInsidePolygon(point, polygon)
    local inside = false
    local count = table.getn(polygon)

    for index = 1, count do
        local nextIndex = index + 1
        if nextIndex > count then
            nextIndex = 1
        end

        local a = polygon[index]
        local b = polygon[nextIndex]
        if IsPointOnSegment(point, a, b) then
            return true
        end

        local crossesRay = (a[3] > point[3]) ~= (b[3] > point[3])
        if crossesRay then
            local intersectionX = a[1] + (point[3] - a[3]) * (b[1] - a[1]) / (b[3] - a[3])
            if point[1] < intersectionX then
                inside = not inside
            end
        end
    end

    return inside
end

local function FindContainingDomain(owner, position)
    local bestDomain = false

    for _, domain in pairs(Domains) do
        if domain.Owner == owner and IsPointInsidePolygon(position, domain.Polygon) then
            -- If boundaries overlap, prefer the smallest containing domain.
            if not bestDomain or domain.Area < bestDomain.Area
                or (domain.Area == bestDomain.Area and domain.Id > bestDomain.Id)
            then
                bestDomain = domain
            end
        end
    end

    return bestDomain
end

local function GetEngineerCategory()
    if not categories or not categories.ENGINEER then
        return false
    end

    local engineerCategory = categories.ENGINEER
    if categories.SUBCOMMANDER then
        engineerCategory = engineerCategory + categories.SUBCOMMANDER
    end

    return engineerCategory
end

local function IsEngineerOrSubcommander(unit)
    local engineerCategory = GetEngineerCategory()
    if not engineerCategory then
        return false
    end

    return EntityCategoryContains(engineerCategory, unit)
end

local function IsKnownAiManaged(unit, owner)
    local brains = ArmyBrains
    if type(brains) ~= "table" then
        return true, "army brain registry unavailable"
    end

    local brain = brains[owner]
    if type(brain) ~= "table" then
        return true, "owning army brain unavailable"
    end

    local managers = brain.BaseManagers
    if managers == nil then
        return false
    end
    if type(managers) ~= "table" then
        return true, "base-manager registry unreadable"
    end

    for _, manager in pairs(managers) do
        if manager then
            local registries = {
                manager.ConstructionEngineers,
                manager.PermanentAssisters,
                manager.ExpansionEngineers,
            }
            for _, registry in pairs(registries) do
                if registry and registry[unit] then
                    return true, "unit is registered with an AI base manager"
                end
            end
        end
    end

    return false
end

local function CheckFreeUnitState(unit, owner)
    local ok, allowed, result = pcall(function()
        if not IsEntity(unit) or unit.Dead or unit.Army ~= owner then
            return false, "unit is no longer an owned live entity"
        end

        if unit.PlatoonHandle then
            return false, "unit is assigned to a platoon"
        end

        local aiManaged, aiReason = IsKnownAiManaged(unit, owner)
        if aiManaged then
            return false, aiReason
        end

        if not unit:IsIdleState() then
            return false, "unit is not idle"
        end

        local queue = unit:GetCommandQueue()
        if type(queue) ~= "table" then
            return false, "command queue is unavailable"
        end
        if table.getn(queue) ~= 0 then
            return false, "unit has existing queued orders"
        end

        if unit:GetGuardedUnit() then
            return false, "unit is guarding another target"
        end

        local protectedStates = {
            "Building",
            "Repairing",
            "Guarding",
            "Upgrading",
            "Capturing",
            "Reclaiming",
            "AssistingCommander",
            "AssistMoving",
        }
        for _, state in pairs(protectedStates) do
            if unit:IsUnitState(state) then
                return false, "unit is in protected state " .. state
            end
        end

        return true
    end)

    if not ok then
        return false, "unit safety check failed: " .. tostring(allowed)
    end
    if not allowed then
        return false, result
    end

    return true
end

local function CheckDomainMoveCandidate(unit, owner, domain, target)
    local freeOk, freeReason = CheckFreeUnitState(unit, owner)
    if not freeOk then
        return false, freeReason
    end

    local ok, allowed, result = pcall(function()
        if not unit:CanPathTo(target) then
            return false, "unit cannot path to the selected point"
        end

        local currentPosition = unit:GetPosition()
        if type(currentPosition) ~= "table"
            or not IsFiniteNumber(currentPosition[1])
            or not IsFiniteNumber(currentPosition[3])
        then
            return false, "unit position is unavailable"
        end

        -- Staff targets an explicit point inside the domain: standing
        -- somewhere inside the polygon must not suppress the walk to that
        -- point (game_28251332:37 of 38 assigned units received no move).
        -- Only skip when the unit already stands at the selected point.
        if DistanceSquared2D(currentPosition, target) < MoveTargetArriveDistanceSquared then
            return false, "unit is already at the selected point"
        end

        return true, currentPosition
    end)

    if not ok then
        return false, "unit safety check failed: " .. tostring(allowed)
    end
    if not allowed then
        return false, result
    end

    return true, result
end

local function TryIssueDomainMove(domain, unit, target)
    if HasTrackedMove(unit) then
        return false, "a previous domain move is still tracked"
    end

    local eligible, reason = CheckDomainMoveCandidate(unit, domain.Owner, domain, target)
    if not eligible then
        return false, reason
    end

    if not IsEngineFunction(IssueMove) or not IsEngineFunction(IssueClearCommands) then
        return false, "move/cancellation command API is unavailable"
    end

    local issued, errorMessage = pcall(IssueMove, { unit }, target)
    if not issued then
        return false, "IssueMove failed: " .. tostring(errorMessage)
    end

    local queue = ReadUnitCommandQueue(unit)
    if not queue then
        -- The unit had an empty queue immediately before this atomic Sim call.
        -- Fail closed rather than leave an untracked domain order behind.
        pcall(IssueClearCommands, { unit })
        return false, "could not read the issued move back from the command queue"
    end

    local queueCount = table.getn(queue)
    local issuedMove = false
    local ambiguousMove = false
    for index = 1, queueCount do
        local command = queue[index]
        if IsMoveCommand(command) and command._c_object ~= nil then
            if issuedMove then
                ambiguousMove = true
            else
                issuedMove = command
            end
        end
    end

    if issuedMove and not ambiguousMove then
        -- The queue was empty before the IssueMove call, so this token identifies
        -- the move just issued. Store the engine's actual target, which may be
        -- normalized differently from the requested click point.
        DomainMoveByUnit[unit] = {
            Owner = domain.Owner,
            DomainId = domain.Id,
            Token = issuedMove._c_object,
            Position = { issuedMove.x, target[2], issuedMove.z },
        }
        return true
    end

    if queueCount == 0 or queueCount == 1 then
        -- The queue was empty before this atomic call; a sole/unreported result
        -- can only be the order just issued. Remove it rather than leave an
        -- untracked command that the domain could not later identify safely.
        pcall(IssueClearCommands, { unit })
    else
        WARN("Supreme Commander Domain E3: could not identify a unique move command; preserving the resulting queue")
    end

    return false, "issued move could not be uniquely tracked in the command queue"
end

local function GetDomainCenter(domain)
    local polygon = domain.Polygon
    local count = table.getn(polygon)
    if count == 0 then
        return false
    end

    local sumX, sumZ = 0, 0
    for index = 1, count do
        sumX = sumX + polygon[index][1]
        sumZ = sumZ + polygon[index][3]
    end

    local centerX = sumX / count
    local centerZ = sumZ / count
    if not IsFiniteNumber(centerX) or not IsFiniteNumber(centerZ) then
        return false
    end

    local ok, height = pcall(GetSurfaceHeight, centerX, centerZ)
    if not ok or not IsFiniteNumber(height) then
        return false
    end

    return { centerX, height + 0.25, centerZ }
end

local function CollectAutoRecruitUnits(owner)
    local brains = ArmyBrains
    if type(brains) ~= "table" then
        return false
    end

    local brain = brains[owner]
    if type(brain) ~= "table" or not IsEngineFunction(brain.GetListOfUnits) then
        return false
    end

    local engineerCategory = GetEngineerCategory()
    if not engineerCategory then
        return false
    end

    local ok, units = pcall(function()
        return brain:GetListOfUnits(engineerCategory, false)
    end)
    if not ok or type(units) ~= "table" then
        return false
    end

    return units
end

local function GetRecruitPriority(unit)
    -- Subcommanders rank above every tech tier; otherwise the blueprint's
    -- TechCategory decides, so "recruit the highest available tier first"
    -- follows engine data instead of hardcoded assumptions.
    local ok, priority = pcall(function()
        if categories.SUBCOMMANDER
            and EntityCategoryContains(categories.SUBCOMMANDER, unit)
        then
            return 100
        end

        local blueprint = unit.Blueprint
        if type(blueprint) == "table" and IsFiniteNumber(blueprint.TechCategory) then
            return blueprint.TechCategory
        end

        return 0
    end)

    if ok and type(priority) == "number" then
        return priority
    end

    return 0
end

local function CheckAutoRecruitCandidate(unit, owner, domain, target)
    local freeOk, freeReason = CheckFreeUnitState(unit, owner)
    if not freeOk then
        return false, freeReason
    end

    -- Returns true plus an "already inside" flag on success.
    local ok, passed, first = pcall(function()
        local currentPosition = unit:GetPosition()
        if type(currentPosition) ~= "table"
            or not IsFiniteNumber(currentPosition[1])
            or not IsFiniteNumber(currentPosition[3])
        then
            return false, "unit position is unavailable"
        end

        if IsPointInsidePolygon(currentPosition, domain.Polygon) then
            return true, true
        end

        if not unit:CanPathTo(target) then
            return false, "unit cannot path to the domain center"
        end

        return true, false
    end)

    if not ok then
        return false, "unit safety check failed: " .. tostring(passed)
    end
    if not passed then
        return false, first
    end

    return true, first
end

local function AutoRecruitForDomain(domain)
    if not IsAutoRecruitAllowed(domain) then
        return 0
    end

    local count = CountMembers(domain)
    if count == 0 then
        -- A fresh or fully emptied domain may drop stale manual exclusions.
        domain.AutoExcluded = {}
    end
    if count >= AutoRecruitTarget then
        return 0
    end

    local target = GetDomainCenter(domain)
    if not target then
        return 0
    end

    local units = CollectAutoRecruitUnits(domain.Owner)
    if not units then
        return 0
    end

    local eligible = {}
    for _, unit in pairs(units) do
        if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            and IsEngineerOrSubcommander(unit)
            and EngineerDomainByUnit[unit] == nil
            and domain.Members[unit] == nil
            and domain.AutoExcluded[unit] == nil
        then
            local ok, inside = CheckAutoRecruitCandidate(unit, domain.Owner, domain, target)
            if ok then
                table.insert(eligible, {
                    Unit = unit,
                    Inside = inside == true,
                    Priority = GetRecruitPriority(unit),
                })
            end
        end
    end

    if table.getn(eligible) == 0 then
        return 0
    end

    table.sort(eligible, function(a, b)
        if a.Priority ~= b.Priority then
            return a.Priority > b.Priority
        end

        local idA = a.Unit.EntityId or 0
        local idB = b.Unit.EntityId or 0
        if idA ~= idB then
            return idA < idB
        end

        return tostring(a.Unit) < tostring(b.Unit)
    end)

    local recruited = 0
    local moved = 0
    local alreadyInside = 0
    for index = 1, table.getn(eligible) do
        if CountMembers(domain) >= AutoRecruitTarget then
            break
        end

        local entry = eligible[index]
        local unit = entry.Unit
        if EngineerDomainByUnit[unit] == nil and domain.Members[unit] == nil then
            domain.Members[unit] = true
            EngineerDomainByUnit[unit] = domain.Id
            recruited = recruited + 1

            if entry.Inside then
                alreadyInside = alreadyInside + 1
            elseif TryIssueDomainMove(domain, unit, target) then
                moved = moved + 1
            end
        end
    end

    if recruited > 0 then
        PublishStaff(domain)
        EnsureRosterMonitor()
        LOG(string.format(
            "Supreme Commander Domain E3: auto-recruit filled domain %d (%d recruited, %d moved, %d already inside; target %d)",
            domain.Id,
            recruited,
            moved,
            alreadyInside,
            AutoRecruitTarget
        ))
    end

    return recruited
end

function AutoRecruitTick()
    local recruited = 0
    for _, domain in pairs(Domains) do
        recruited = recruited + AutoRecruitForDomain(domain)
    end

    return recruited
end

function RosterTick()
    PruneStaleMembers()
    PruneTrackedMoves()
    AutoRecruitTick()
    -- Job work piggybacks on the roster cadence: no per-tick engine traffic.
    local jobsOk, jobsTick = pcall(function()
        return JobsTick
    end)
    if jobsOk and type(jobsTick) == "function" then
        jobsTick()
    end
end

function AssignSelected(data, selection, secureUnits)
    local owner = GetRequestingArmy()
    if not owner then
        return
    end

    local position = ReadPosition(data)
    if not position then
        LOG(string.format("Supreme Commander Domain E2: rejected invalid staffing click from army %d", owner))
        return
    end

    local domain = FindContainingDomain(owner, position)
    if not domain then
        LOG(string.format("Supreme Commander Domain E2: no owned domain at staffing click for army %d", owner))
        return
    end

    -- The SimCallbacks hook passes the game's SecureUnits validator, which
    -- lives in that chunk's module environment. Fall back to a guarded
    -- global read for harnesses that expose it directly; never read the
    -- global bare (FAF strict globals raise on missing names).
    if type(secureUnits) ~= "function" then
        local readOk, validator = pcall(function()
            return SecureUnits
        end)
        secureUnits = (readOk and validator) or false
    end
    if type(secureUnits) ~= "function" then
        WARN("Supreme Commander Domain E2: SecureUnits validator unavailable; staffing request ignored")
        return
    end

    local ok, units = pcall(secureUnits, selection)
    if not ok or type(units) ~= "table" then
        WARN("Supreme Commander Domain E2: could not validate selected units for staffing")
        return
    end

    local changedDomains = {}
    local seen = {}
    local assigned = 0
    local released = 0
    local ignored = 0
    local moved = 0
    local alreadyInside = 0
    local moveSkipped = 0
    local delegated = 0

    -- Staff click on an unfinished structure delegates the build to the job
    -- engine (JOBS.md: a manual anchor overrides the architect filter);
    -- plain ground clicks keep the original move behaviour.
    local anchorStructure = false
    local anchorOk, findAnchor = pcall(function()
        return FindJobAnchorAt
    end)
    if anchorOk and type(findAnchor) == "function" then
        anchorStructure = findAnchor(domain, position) or false
    end

    for _, unit in pairs(units) do
        if not seen[unit] then
            seen[unit] = true

            if IsEntity(unit) and not unit.Dead and unit.Army == owner
                and IsEngineerOrSubcommander(unit)
            then
                local previousId = EngineerDomainByUnit[unit]
                if previousId == domain.Id then
                    if anchorStructure then
                        -- Clicking a construction delegates instead of
                        -- releasing: existing staff joins the anchor job and
                        -- keeps its roster spot (manual anchor overrides the
                        -- toggle; release still works on plain ground clicks).
                        local joinOk, tryJoin = pcall(function()
                            return TryJoinJobAnchor
                        end)
                        if joinOk and type(tryJoin) == "function"
                            and tryJoin(domain, anchorStructure, unit)
                        then
                            delegated = delegated + 1
                        end
                    else
                        local wasExplicit = domain.ExplicitMembers[unit] == true
                        domain.Members[unit] = nil
                        domain.ExplicitMembers[unit] = nil
                        if not wasExplicit then
                            -- A manual release of an auto-recruited member must
                            -- stick: remember it so the next auto tick does not
                            -- hire the same unit straight back.
                            domain.AutoExcluded[unit] = true
                        end
                        EngineerDomainByUnit[unit] = nil
                        CancelOwnedMove(domain.Id, unit)
                        released = released + 1
                        changedDomains[domain.Id] = domain
                    end
                else
                    local previousDomain = previousId and Domains[previousId]
                    if previousDomain then
                        local wasExplicit = previousDomain.ExplicitMembers[unit] == true
                        previousDomain.Members[unit] = nil
                        previousDomain.ExplicitMembers[unit] = nil
                        if not wasExplicit then
                            previousDomain.AutoExcluded[unit] = true
                        end
                        changedDomains[previousDomain.Id] = previousDomain
                    end
                    if previousId then
                        CancelOwnedMove(previousId, unit)
                    end

                    domain.Members[unit] = true
                    domain.ExplicitMembers[unit] = true
                    domain.AutoExcluded[unit] = nil
                    EngineerDomainByUnit[unit] = domain.Id
                    assigned = assigned + 1
                    changedDomains[domain.Id] = domain

                    local joined = false
                    if anchorStructure then
                        local joinOk, tryJoin = pcall(function()
                            return TryJoinJobAnchor
                        end)
                        if joinOk and type(tryJoin) == "function" then
                            joined = tryJoin(domain, anchorStructure, unit) == true
                        end
                    end

                    if joined then
                        delegated = delegated + 1
                    else
                        local issued, moveReason = TryIssueDomainMove(domain, unit, position)
                        if issued then
                            moved = moved + 1
                        elseif moveReason == "unit is already at the selected point" then
                            alreadyInside = alreadyInside + 1
                        else
                            moveSkipped = moveSkipped + 1
                            LOG(string.format(
                                "Supreme Commander Domain E3: registered unit %s without a move (%s)",
                                tostring(unit.EntityId or "unknown"),
                                tostring(moveReason)
                            ))
                        end
                    end
                end
            else
                ignored = ignored + 1
            end
        end
    end

    for _, changedDomain in pairs(changedDomains) do
        PublishStaff(changedDomain)
    end

    if assigned > 0 then
        EnsureRosterMonitor()
    end

    if assigned == 0 and released == 0 then
        LOG(string.format(
            "Supreme Commander Domain E2: no eligible selected engineers for domain %d (ignored %d)",
            domain.Id,
            ignored
        ))
        return
    end

    LOG(string.format(
        "Supreme Commander Domain E3: staffing updated for domain %d (assigned %d, released %d, moved %d, already inside %d, move skipped %d, delegated to job %d, ignored %d, total %d)",
        domain.Id,
        assigned,
        released,
        moved,
        alreadyInside,
        moveSkipped,
        delegated,
        ignored,
        CountMembers(domain)
    ))
end

function RemoveAtPosition(data)
    local owner = GetRequestingArmy()
    if not owner then
        return
    end

    local position = ReadPosition(data)
    if not position then
        return
    end

    local domain = FindContainingDomain(owner, position)
    if not domain then
        return
    end

    for unit in pairs(domain.Members) do
        if EngineerDomainByUnit[unit] == domain.Id then
            EngineerDomainByUnit[unit] = nil
        end
        CancelOwnedMove(domain.Id, unit)
    end

    -- Release job workers before the domain disappears: clear only our own
    -- job commands and skip the home walk (there is no home any more).
    local releaseOk, releaseJobs = pcall(function()
        return ReleaseDomainJobs
    end)
    if releaseOk and type(releaseJobs) == "function" then
        releaseJobs(domain)
    end

    Domains[domain.Id] = nil

    -- Publish the emptied jobs snapshot immediately: the roster monitor may
    -- stop before the next JobsTick, which would leave the UI stale. The
    -- flush runs before the remove event so "remove" stays the stream's
    -- terminal action for this deletion.
    local flushOk, flushJobs = pcall(function()
        return FlushJobsPublish
    end)
    if flushOk and type(flushJobs) == "function" then
        flushJobs()
    end

    Publish({ Action = "remove", Id = domain.Id })
    LOG(string.format(
        "Supreme Commander Domain E2: removed rectangular domain %d for army %d",
        domain.Id,
        owner
    ))
end

-- Task capability gates for the upcoming jobs stage. Build capability is
-- blueprint-driven through Unit:CanBuild, so tech limits (a T1 engineer
-- cannot build a T2 turret), field-engineer restrictions, and modded
-- engineers with modded build lists all come from engine blueprint data
-- instead of hardcoded tier rules.

function CanEngineerBuildBlueprint(unit, blueprintId)
    if type(blueprintId) ~= "string" and type(blueprintId) ~= "table" then
        return false, "blueprint id must be a string or an entity category"
    end

    local ok, passed, reason = pcall(function()
        if not IsEntity(unit) or unit.Dead then
            return false, "unit is not a live entity"
        end
        if not IsEngineerOrSubcommander(unit) then
            return false, "unit is not an engineer or subcommander"
        end
        if not IsEngineFunction(unit.CanBuild) then
            return false, "CanBuild API is unavailable on this unit"
        end
        if not unit:CanBuild(blueprintId) then
            return false, "engineer cannot build the requested blueprint"
        end

        return true
    end)

    if not ok then
        return false, "capability check failed: " .. tostring(passed)
    end
    if not passed then
        return false, reason
    end

    return true
end

function CanEngineerHandleTask(unit, task)
    if type(task) ~= "table" or type(task.Type) ~= "string" then
        return false, "task must be a table with a string Type"
    end

    if task.Type == "build" then
        return CanEngineerBuildBlueprint(unit, task.BlueprintId)
    end

    local ok, passed, reason = pcall(function()
        if not IsEntity(unit) or unit.Dead then
            return false, "unit is not a live entity"
        end
        if not IsEngineerOrSubcommander(unit) then
            return false, "unit is not an engineer or subcommander"
        end

        if task.Type == "repair" then
            -- Any live engineer can repair an existing structure; the engine
            -- validates the actual repair target when the order is issued.
            return true
        end

        if task.Type == "move" then
            if type(task.Target) ~= "table" then
                return false, "move task requires a target position"
            end
            if not IsEngineFunction(unit.CanPathTo) or not unit:CanPathTo(task.Target) then
                return false, "engineer cannot path to the task target"
            end

            return true
        end

        return false, "unknown task type " .. tostring(task.Type)
    end)

    if not ok then
        return false, "capability check failed: " .. tostring(passed)
    end
    if not passed then
        return false, reason
    end

    return true
end

-- ============================================================================
-- E4 job engine (JOBS.md): structure repair / rebuild / assist with worker
-- escalation, the architect-of-change journal and strictly bounded engine
-- traffic. Everything here runs from JobsTick on the RosterTick cadence.
-- ============================================================================

local JobsTickCounter = 0
local JobsDirty = false      -- a lifecycle change wants a Sync publish
local ModBuildJournal = {}   -- position key -> { BlueprintId, State, DomainId, Worker, Tick }
local JournalOrder = {}      -- FIFO order of journal keys (bounded by ModJournalCap)
local JobByUnit = {}         -- unit -> job record (single job per unit)
local PendingHomeMoves = {}  -- released workers waiting for their centre walk

local JobsMetrics = {
    Scans = 0,
    StructuresSeen = 0,
    RepairCreated = 0,
    RebuildCreated = 0,
    AssistCreated = 0,
    AnchorCreated = 0,
    ArchitectSkipped = 0,
    Completed = 0,
    Closed = 0,
    Assigned = 0,
    Released = 0,
    WorkersLost = 0,
    Escalations = 0,
    Resumes = 0,
    BudgetHits = 0,
    OrdersIssued = 0,
    JournalEvicted = 0,
    ExternalTakeovers = 0,
    HomeMoves = 0,
    RejectNotIdle = 0,
    RejectQueue = 0,
    RejectAi = 0,
    RejectProtected = 0,
    RejectCapability = 0,
    RejectNoPath = 0,
    RejectOther = 0,
    ExternalRepair = 0,
}

local function GetStructureCategory()
    if not categories then
        return false
    end

    return categories.STRUCTURE or false
end

local function IsInsideBounds(domain, position)
    local bounds = domain.Bounds
    if type(bounds) ~= "table" then
        return false
    end

    return position[1] >= bounds.MinX and position[1] <= bounds.MaxX
        and position[3] >= bounds.MinZ and position[3] <= bounds.MaxZ
end

local function PositionKey(position)
    return string.format(
        "%d:%d",
        math.floor(position[1] + 0.5),
        math.floor(position[3] + 0.5)
    )
end

local function DomainJobs(domain)
    if type(domain.Jobs) ~= "table" then
        domain.Jobs = {}
    end

    return domain.Jobs
end

local function RecordModBuild(domain, position, blueprintId)
    local key = PositionKey(position)
    ModBuildJournal[key] = {
        BlueprintId = blueprintId,
        State = "ordered",
        DomainId = domain.Id,
        Worker = false,
        Tick = JobsTickCounter,
    }
    table.insert(JournalOrder, key)

    -- Bounded memory: FIFO eviction no matter how many orders we issue.
    while table.getn(JournalOrder) > ModJournalCap do
        local evicted = table.remove(JournalOrder, 1)
        if ModBuildJournal[evicted] ~= nil then
            ModBuildJournal[evicted] = nil
            JobsMetrics.JournalEvicted = JobsMetrics.JournalEvicted + 1
        end
    end
end

local function ForgetModBuild(position)
    local key = PositionKey(position)
    if ModBuildJournal[key] ~= nil then
        ModBuildJournal[key] = nil
    end
end

local function CreateJob(domain, key, kind, position, blueprintId, target, anchor)
    local jobs = DomainJobs(domain)
    if jobs[key] then
        return jobs[key]
    end

    local count = 0
    for _ in pairs(jobs) do
        count = count + 1
    end
    if count >= MaxJobsPerDomain then
        return false
    end

    -- Rebuild work is slow and sometimes has no capable candidate at all
    -- (tech gate), so it may hold at most MaxRebuildJobsPerDomain slots:
    -- game_28251918 ended with 10 rebuilds filling all 12 job slots and
    -- every remaining damaged structure waiting outside the queue.
    if kind == "rebuild" then
        local rebuilds = 0
        for _, existing in pairs(jobs) do
            if existing.Kind == "rebuild" then
                rebuilds = rebuilds + 1
            end
        end
        if rebuilds >= MaxRebuildJobsPerDomain then
            return false
        end
    end

    local job = {
        Key = key,
        Kind = kind,
        DomainId = domain.Id,
        Pos = { position[1], position[2], position[3] },
        BlueprintId = blueprintId or false,
        Target = target or false,
        Workers = {},
        WorkerCount = 0,
        CreatedTick = JobsTickCounter,
        LastProgress = -1,
        LastProgressTick = JobsTickCounter,
        FoundedProgress = false,
        ArrivedTick = false,
        EverWorked = false,
        Anchor = anchor and true or false,
    }
    jobs[key] = job
    JobsDirty = true

    if kind == "repair" then
        JobsMetrics.RepairCreated = JobsMetrics.RepairCreated + 1
    elseif kind == "rebuild" then
        JobsMetrics.RebuildCreated = JobsMetrics.RebuildCreated + 1
    else
        JobsMetrics.AssistCreated = JobsMetrics.AssistCreated + 1
    end

    LOG(string.format(
        "Supreme Commander Domain E4: %s job %s created for domain %d at (%.1f, %.1f)%s",
        kind,
        key,
        domain.Id,
        job.Pos[1],
        job.Pos[3],
        job.Anchor and " [manual anchor]" or ""
    ))

    return job
end

local function JobCapabilityOk(job, unit)
    -- The primary builder of a not-yet-placed rebuild must pass the same
    -- blueprint capability gate as auto-recruit; assisters of an existing
    -- foundation only need to be live engineers (engine assist is universal).
    if job.Kind == "rebuild" and job.BlueprintId and job.Target == false then
        return CanEngineerBuildBlueprint(unit, job.BlueprintId)
    end

    local passed, reason = CanEngineerHandleTask(unit, { Type = "repair" })
    return passed == true, reason
end

local function IssueJobOrder(domain, job, unit)
    if JobByUnit[unit] ~= nil then
        return false
    end
    if not IsEngineFunction(IssueRepair) or not IsEngineFunction(IssueGuard)
        or not IsEngineFunction(IssueBuildMobile)
    then
        return false
    end

    local ok, token = pcall(function()
        if job.Kind == "repair" and job.Target then
            return IssueRepair({ unit }, job.Target)
        elseif job.Target then
            -- Rebuild with a placed foundation, or an assist anchor: guarding
            -- a structure under construction is the engine's assist command.
            return IssueGuard({ unit }, job.Target)
        elseif job.BlueprintId then
            return IssueBuildMobile({ unit }, job.Pos, job.BlueprintId, {})
        end

        return false
    end)

    if not ok or token == nil or token == false then
        return false
    end

    if job.BlueprintId and job.Target == false then
        local key = PositionKey(job.Pos)
        local entry = ModBuildJournal[key]
        if entry == nil then
            RecordModBuild(domain, job.Pos, job.BlueprintId)
            entry = ModBuildJournal[key]
        end
        if entry then
            entry.State = "ordered"
            entry.Worker = unit
        end
    end

    job.Workers[unit] = token
    job.WorkerCount = job.WorkerCount + 1
    domain.JobWorkersCount = domain.JobWorkersCount + 1
    JobByUnit[unit] = job
    job.EverWorked = true
    JobsMetrics.Assigned = JobsMetrics.Assigned + 1
    JobsMetrics.OrdersIssued = JobsMetrics.OrdersIssued + 1
    JobsDirty = true
    if job.WorkerCount == 1 then
        -- First worker of a fresh job: proves jobs actually receive workers
        -- (the metric line alone couldn't show it, game_28252616 review).
        LOG(string.format(
            "Supreme Commander Domain E4: job %s first worker unit %s",
            job.Key, tostring(unit.EntityId or "?")))
    end
    return true
end

local RejectLogged = {}

-- First command of a busy unit's queue: distinguishes a real foreign order
-- (move/repair/guard — command type in the log) from a false "not idle"
-- flag on a freshly spawned unit with an empty queue (game_28252206
-- mystery:67 spawned engineers reported busy with no orders in replay).
local function QueuePeek(unit)
    local ok, queue = pcall(function()
        if unit.GetCommandQueue == nil then return nil end
        return unit:GetCommandQueue()
    end)
    if not ok or type(queue) ~= "table" then
        return "queue=?"
    end
    local first = queue[1]
    local firstType = "-"
    if type(first) == "table" then
        firstType = tostring(first.commandType or first.CommandType or first.type or "?")
    end
    local secondType = "-"
    local second = queue[2]
    if type(second) == "table" then
        secondType = tostring(second.commandType or second.CommandType or second.type or "?")
    end
    return "queue_n=" .. table.getn(queue)
        .. " q1=" .. firstType .. " q2=" .. secondType
end

-- Why a free-engineer candidate was skipped. Counted per class and logged
-- once per class so a client log names the blocker behind Assigned=0
-- (game_28252206: the panel showed zero assignments with jobs open).
local function NoteReject(class, unit, reason)
    if class == "not_idle" or class == "queue" then
        reason = tostring(reason or "") .. " [" .. QueuePeek(unit) .. "]"
    end
    if class == "not_idle" then
        JobsMetrics.RejectNotIdle = JobsMetrics.RejectNotIdle + 1
    elseif class == "queue" then
        JobsMetrics.RejectQueue = JobsMetrics.RejectQueue + 1
    elseif class == "ai" then
        JobsMetrics.RejectAi = JobsMetrics.RejectAi + 1
    elseif class == "protected" then
        JobsMetrics.RejectProtected = JobsMetrics.RejectProtected + 1
    elseif class == "capability" then
        JobsMetrics.RejectCapability = JobsMetrics.RejectCapability + 1
    elseif class == "no_path" then
        JobsMetrics.RejectNoPath = JobsMetrics.RejectNoPath + 1
    else
        JobsMetrics.RejectOther = JobsMetrics.RejectOther + 1
    end

    if not RejectLogged[class] then
        RejectLogged[class] = true
        LOG(string.format(
            "Supreme Commander Domain E4: job candidate rejected (%s) unit %s: %s",
            class,
            tostring(unit.EntityId or "?"),
            tostring(reason or "")
        ))
    end
end

local function FreeRejectClass(reason)
    local text = type(reason) == "string" and reason or ""
    if string.find(text, "not idle", 1, true) then
        return "not_idle"
    end
    if string.find(text, "queued orders", 1, true)
        or string.find(text, "queue is unavailable", 1, true)
    then
        return "queue"
    end
    if string.find(text, "platoon", 1, true)
        or string.find(text, "AI", 1, true)
        or string.find(text, "manager", 1, true)
        or string.find(text, "brain", 1, true)
    then
        return "ai"
    end
    if string.find(text, "guarding", 1, true)
        or string.find(text, "protected", 1, true)
    then
        return "protected"
    end
    return "other"
end

local function CollectJobCandidates(domain, job)
    local units = CollectAutoRecruitUnits(domain.Owner)
    if not units then
        return {}
    end

    local eligible = {}
    for _, unit in pairs(units) do
        if IsEntity(unit) and not unit.Dead
            and JobByUnit[unit] == nil
            and domain.AutoExcluded[unit] == nil
        then
            local freeOk, freeReason = CheckFreeUnitState(unit, domain.Owner)
            if not freeOk then
                NoteReject(FreeRejectClass(freeReason), unit, freeReason)
            else
                local capabilityOk, capabilityReason = JobCapabilityOk(job, unit)
                if not capabilityOk then
                    NoteReject("capability", unit, capabilityReason)
                else
                    local pathOk = true
                    local pathRead, canPath = pcall(function()
                        return unit:CanPathTo(job.Pos)
                    end)
                    if not pathRead or canPath == false then
                        pathOk = false
                        NoteReject("no_path", unit, "cannot path to job target")
                    end

                    if pathOk then
                        local dist = 0
                        local posRead, pos = pcall(function()
                            return unit:GetPosition()
                        end)
                        if posRead and type(pos) == "table" then
                            dist = DistanceSquared2D(pos, job.Pos)
                        end
                        table.insert(eligible, { Unit = unit, Dist = dist })
                    end
                end
            end
        end
    end

    table.sort(eligible, function(a, b)
        if a.Dist ~= b.Dist then
            return a.Dist < b.Dist
        end

        local idA = a.Unit.EntityId or 0
        local idB = b.Unit.EntityId or 0
        if idA ~= idB then
            return idA < idB
        end

        return tostring(a.Unit) < tostring(b.Unit)
    end)

    return eligible
end

local function AssignJobWorker(domain, job)
    if job.WorkerCount >= MaxWorkersPerJob then
        return false, "job worker cap reached"
    end
    if domain.JobWorkersCount >= JobWorkerCap then
        return false, "domain job worker cap reached"
    end

    local candidates = CollectJobCandidates(domain, job)
    if table.getn(candidates) == 0 then
        return false, "no free engineer candidates"
    end

    for index = 1, table.getn(candidates) do
        local unit = candidates[index].Unit
        if IssueJobOrder(domain, job, unit) then
            return true
        end
    end

    return false, "all candidates rejected the order"
end

local function ClearOwnedToken(unit, token)
    if token == nil then
        return
    end

    local queue = ReadUnitCommandQueue(unit)
    if not queue then
        return
    end

    local queueCount = table.getn(queue)
    local found = false
    for index = 1, queueCount do
        if queue[index]._c_object == token then
            found = true
            break
        end
    end

    if not found then
        return
    end

    if queueCount == 1 then
        pcall(IssueClearCommands, { unit })
    else
        -- Never wipe foreign orders (same safety rule as CancelOwnedMove).
        WARN(string.format(
            "Supreme Commander Domain E4: preserved unit %s queue because the job command is not its sole command",
            tostring(unit.EntityId or "unknown")
        ))
    end
end

local function ReleaseJobWorker(domain, job, unit, moveHome)
    local token = job.Workers[unit]
    job.Workers[unit] = nil
    if job.WorkerCount > 0 then
        job.WorkerCount = job.WorkerCount - 1
    end
    if domain.JobWorkersCount > 0 then
        domain.JobWorkersCount = domain.JobWorkersCount - 1
    end
    if JobByUnit[unit] == job then
        JobByUnit[unit] = nil
    end
    JobsMetrics.Released = JobsMetrics.Released + 1

    ClearOwnedToken(unit, token)

    if moveHome and JobCompletionPolicy == "centre" then
        table.insert(PendingHomeMoves, {
            Unit = unit,
            DomainId = domain.Id,
            Attempts = 0,
        })
    end
end

local function FinishJob(domain, job, reason, closed)
    local workers = {}
    for unit in pairs(job.Workers) do
        table.insert(workers, unit)
    end
    for _, unit in pairs(workers) do
        ReleaseJobWorker(domain, job, unit, not closed)
    end

    local jobs = DomainJobs(domain)
    jobs[job.Key] = nil
    if job.Kind == "rebuild" then
        ForgetModBuild(job.Pos)
    end

    if closed then
        JobsMetrics.Closed = JobsMetrics.Closed + 1
    else
        JobsMetrics.Completed = JobsMetrics.Completed + 1
    end
    JobsDirty = true

    LOG(string.format(
        "Supreme Commander Domain E4: job %s %s (%s)",
        job.Key,
        closed and "closed" or "completed",
        reason
    ))
end

-- True when at least one assigned worker has actually reached the target:
-- escalation must never pile walkers onto a job nobody has started yet
-- (game_28252206: engineers travelled together instead of working).
local function JobHasArrivedWorker(job)
    for unit in pairs(job.Workers) do
        local posRead, pos = pcall(function()
            return unit:GetPosition()
        end)
        if posRead and type(pos) == "table"
            and DistanceSquared2D(pos, job.Pos) <= WorkerArriveRadiusSq
        then
            return true
        end
    end
    return false
end

local function ProcessJob(domain, job)
    -- 1) drop dead workers (their orders died with them)
    for unit in pairs(job.Workers) do
        local aliveRead, alive = pcall(function()
            return IsEntity(unit) and not unit.Dead
        end)
        if not aliveRead or not alive then
            job.Workers[unit] = nil
            if job.WorkerCount > 0 then
                job.WorkerCount = job.WorkerCount - 1
            end
            if domain.JobWorkersCount > 0 then
                domain.JobWorkersCount = domain.JobWorkersCount - 1
            end
            if JobByUnit[unit] == job then
                JobByUnit[unit] = nil
            end
            JobsMetrics.WorkersLost = JobsMetrics.WorkersLost + 1
        end
    end

    -- 2) target lifecycle
    local rec = false
    if job.Target then
        local aliveRead, alive = pcall(function()
            return IsEntity(job.Target) and not job.Target.Dead
        end)
        if not aliveRead or not alive then
            if job.Kind == "rebuild" then
                job.Target = false
                job.FoundedProgress = false
            else
                FinishJob(domain, job, "target lost", true)
                return
            end
        else
            rec = domain.Structures[job.Target]
            if rec == nil then
                if job.Kind == "rebuild" then
                    job.Target = false
                    job.FoundedProgress = false
                else
                    FinishJob(domain, job, "target missing from snapshot", true)
                    return
                end
            end
        end
    end

    -- 3) completion checks
    if job.Target and rec then
        if job.Kind == "repair" then
            if rec.Hp >= RepairHealthThreshold then
                FinishJob(domain, job, "repaired", false)
                return
            end
        else
            if not rec.BeingBuilt then
                FinishJob(domain, job, "construction finished", false)
                return
            end

            if job.WorkerCount == 0 and job.FoundedProgress ~= false
                and rec.Progress > job.FoundedProgress + 0.001
            then
                -- Nobody of ours works it, yet progress moved: the player
                -- took the build over (architect rule) — stand down.
                JobsMetrics.ExternalTakeovers = JobsMetrics.ExternalTakeovers + 1
                FinishJob(domain, job, "externally taken over", true)
                return
            end
        end
    end

    -- 4) progress tracking and escalation (+1 worker on a stalled window)
    local progressMetric = false
    if job.Target and rec then
        if job.Kind == "repair" then
            progressMetric = rec.Hp
        elseif rec.BeingBuilt then
            progressMetric = rec.Progress
        end
    end

    -- Arrival bookkeeping: while every worker is still travelling the stall
    -- clock does not run; it starts when the first worker reaches the target,
    -- so the escalation window measures real work time (user request).
    if job.WorkerCount > 0 then
        local arrived = JobHasArrivedWorker(job)
        if arrived and job.ArrivedTick == false then
            job.ArrivedTick = JobsTickCounter
            job.LastProgressTick = JobsTickCounter
        elseif not arrived then
            job.ArrivedTick = false
        end
    else
        job.ArrivedTick = false
    end

    if progressMetric ~= false then
        if progressMetric > job.LastProgress + 0.0001 then
            if job.Kind == "repair" and job.WorkerCount == 0
                and job.LastProgress > 0
            then
                -- hp rose while no worker of ours holds the job: somebody
                -- else is repairing. Counted so the next client log can tell
                -- external repairs from our own (game_28252206 mystery).
                JobsMetrics.ExternalRepair = JobsMetrics.ExternalRepair + 1
                if not job.ExternalLogged then
                    job.ExternalLogged = true
                    LOG(string.format(
                        "Supreme Commander Domain E4: job %s progressed with no assigned worker (external repair)",
                        job.Key
                    ))
                end
            end
            job.LastProgress = progressMetric
            job.LastProgressTick = JobsTickCounter
        elseif JobsTickCounter - job.LastProgressTick >= EscalationWindowTicks
            and job.WorkerCount > 0
            and job.ArrivedTick ~= false
        then
            job.LastProgressTick = JobsTickCounter
            if job.WorkerCount < MaxWorkersPerJob
                and domain.JobWorkersCount < JobWorkerCap
            then
                local ok = AssignJobWorker(domain, job)
                if ok then
                    JobsMetrics.Escalations = JobsMetrics.Escalations + 1
                    LOG(string.format(
                        "Supreme Commander Domain E4: job %s escalated to %d workers",
                        job.Key,
                        job.WorkerCount
                    ))
                end
            end
        end
    end

    -- 5) fill vacant slots / resume after a dead worker
    if job.WorkerCount == 0 then
        local resumed = job.EverWorked
        local ok = AssignJobWorker(domain, job)
        if ok and resumed then
            JobsMetrics.Resumes = JobsMetrics.Resumes + 1
            LOG(string.format(
                "Supreme Commander Domain E4: job %s resumed with a new worker",
                job.Key
            ))
        end
    end
end

local function FetchStructureList(owner)
    local brains = ArmyBrains
    if type(brains) ~= "table" then
        return false
    end

    local brain = brains[owner]
    if type(brain) ~= "table" or not IsEngineFunction(brain.GetListOfUnits) then
        return false
    end

    local category = GetStructureCategory()
    if not category then
        return false
    end

    local ok, units = pcall(function()
        return brain:GetListOfUnits(category, false)
    end)
    if not ok or type(units) ~= "table" then
        return false
    end

    return units
end

local function ScanStructuresForDomain(domain, list)
    -- Enumeration unavailable this tick: keep the previous snapshot. Diffing
    -- against an empty world would spawn mass rebuild jobs.
    if list == false or list == nil then
        return
    end

    local seen = {}
    local count = 0
    for _, unit in pairs(list) do
        if IsEntity(unit) and not unit.Dead then
            local posRead, pos = pcall(function()
                return unit:GetPosition()
            end)
            if posRead and type(pos) == "table"
                and IsFiniteNumber(pos[1]) and IsFiniteNumber(pos[3])
                and IsInsideBounds(domain, pos)
            then
                local rec = {
                    Pos = { pos[1], pos[2], pos[3] },
                    Bp = false,
                    Hp = 1,
                    BeingBuilt = false,
                    Progress = 0,
                }

                local bpRead, blueprint = pcall(function()
                    return unit:GetBlueprint()
                end)
                if bpRead and type(blueprint) == "table" then
                    rec.Bp = blueprint.BlueprintId or false
                end

                local healthRead, health, maxHealth = pcall(function()
                    return unit:GetHealth(), unit:GetMaxHealth()
                end)
                if healthRead and type(health) == "number"
                    and type(maxHealth) == "number" and maxHealth > 0
                then
                    rec.Hp = health / maxHealth
                end

                local builtRead, beingBuilt = pcall(function()
                    return unit:IsBeingBuilt()
                end)
                if builtRead then
                    rec.BeingBuilt = beingBuilt and true or false
                end

                if rec.BeingBuilt then
                    local progressRead, progress = pcall(function()
                        return unit:GetWorkProgress()
                    end)
                    if progressRead and type(progress) == "number" then
                        rec.Progress = progress
                    end
                end

                seen[unit] = rec
                count = count + 1
            end
        end
    end
    JobsMetrics.StructuresSeen = JobsMetrics.StructuresSeen + count

    -- 3) damaged completed structures first: repair is fast and must win
    -- job slots over slow rebuild work (game_28251918: rebuilds starved it).
    for unit, rec in pairs(seen) do
        if not rec.BeingBuilt and rec.Hp < RepairHealthThreshold then
            -- Domain infrastructure repair, no architect filter (JOBS.md).
            -- Stable key: EntityId (the old tostring(unit) gave a table
            -- address in the log, game_28252616).
            CreateJob(
                domain,
                "repair:" .. tostring(unit.EntityId or PositionKey(rec.Pos)),
                "repair",
                rec.Pos,
                rec.Bp,
                unit,
                false
            )
        end
    end

    -- 3a) structures that vanished from the snapshot: rebuild them
    -- (sub-capped by MaxRebuildJobsPerDomain inside CreateJob).
    for unit, rec in pairs(domain.Structures) do
        if seen[unit] == nil and not rec.BeingBuilt and rec.Bp then
            local position = rec.Pos
            local job = CreateJob(
                domain,
                "rebuild:" .. PositionKey(position),
                "rebuild",
                position,
                rec.Bp,
                false,
                false
            )
            if job and job.CreatedTick == JobsTickCounter then
                RecordModBuild(domain, position, rec.Bp)
            end
        end
    end

    -- 3b) structures currently under construction: architect classification.
    for unit, rec in pairs(seen) do
        if rec.BeingBuilt then
            local key = PositionKey(rec.Pos)
            local entry = ModBuildJournal[key]
            local jobs = DomainJobs(domain)
            local existingRebuild = jobs["rebuild:" .. key]

            if entry ~= nil and entry.DomainId == domain.Id then
                -- Our chain: (re)attach the foundation to the rebuild job.
                local job = existingRebuild
                if job == nil then
                    job = CreateJob(
                        domain,
                        "rebuild:" .. key,
                        "rebuild",
                        rec.Pos,
                        rec.Bp or entry.BlueprintId,
                        unit,
                        false
                    )
                end
                if job and job.Target == false then
                    job.Target = unit
                    job.FoundedProgress = rec.Progress
                end
                if entry.State ~= "foundation" then
                    entry.State = "foundation"
                end
            elseif jobs["assist:" .. tostring(unit.EntityId or PositionKey(rec.Pos))] ~= nil then
                -- Manual anchor job already owns this structure.
            elseif domain.IgnoredStructures[unit] == nil then
                -- Architect is the player/AI: remember the skip exactly once.
                domain.IgnoredStructures[unit] = true
                JobsMetrics.ArchitectSkipped = JobsMetrics.ArchitectSkipped + 1
                JobsDirty = true
                LOG(string.format(
                    "Supreme Commander Domain E4: ignoring externally started construction at (%.1f, %.1f)",
                    rec.Pos[1],
                    rec.Pos[3]
                ))
            end
        end
    end

    -- prune bookkeeping for units that left the snapshot
    for unit in pairs(domain.IgnoredStructures) do
        if seen[unit] == nil then
            domain.IgnoredStructures[unit] = nil
        end
    end

    domain.Structures = seen
end

local function ProcessPendingHomeMoves()
    if table.getn(PendingHomeMoves) == 0 then
        return
    end

    local remaining = {}
    for _, entry in pairs(PendingHomeMoves) do
        local unit = entry.Unit
        local aliveRead, alive = pcall(function()
            return IsEntity(unit) and not unit.Dead
        end)
        local domain = Domains[entry.DomainId]

        if aliveRead and alive and domain then
            local center = GetDomainCenter(domain)
            if center then
                local issued, reason = TryIssueDomainMove(domain, unit, center)
                if issued or reason == "unit is already at the selected point" then
                    JobsMetrics.HomeMoves = JobsMetrics.HomeMoves + 1
                else
                    entry.Attempts = entry.Attempts + 1
                    if entry.Attempts < 10 then
                        table.insert(remaining, entry)
                    end
                end
            end
        end
    end

    PendingHomeMoves = remaining
end

local function BuildJobsSnapshot()
    local snapshot = { Metrics = {}, Domains = {} }
    for key, value in pairs(JobsMetrics) do
        snapshot.Metrics[key] = value
    end
    snapshot.Metrics.Rejects = JobsMetrics.RejectNotIdle + JobsMetrics.RejectQueue
        + JobsMetrics.RejectAi + JobsMetrics.RejectProtected
        + JobsMetrics.RejectCapability + JobsMetrics.RejectNoPath
        + JobsMetrics.RejectOther

    for id, domain in pairs(Domains) do
        local jobs = {}
        for key, job in pairs(DomainJobs(domain)) do
            table.insert(jobs, {
                Key = key,
                Kind = job.Kind,
                Workers = job.WorkerCount,
                Anchor = job.Anchor,
                HasTarget = job.Target and true or false,
                Pos = { job.Pos[1], job.Pos[2], job.Pos[3] },
            })
        end
        snapshot.Domains[tostring(id)] = {
            Id = id,
            JobWorkers = domain.JobWorkersCount,
            Jobs = jobs,
        }
    end

    return snapshot
end

function FlushJobsPublish()
    if not JobsDirty then
        return false
    end

    JobsDirty = false
    local snapshot = BuildJobsSnapshot()
    Publish({
        Action = "jobs",
        Metrics = snapshot.Metrics,
        Domains = snapshot.Domains,
    })
    return true
end

function JobsTick()
    JobsTickCounter = JobsTickCounter + 1
    if next(Domains) == nil then
        -- The last domain is gone: push the emptied snapshot right away,
        -- the roster monitor may stop before another tick runs.
        FlushJobsPublish()
        return
    end

    -- One structure enumeration per owner for the whole tick, then per-domain
    -- scans (O(4) bounds) and a strictly budgeted state machine.
    local structureLists = {}
    for _, domain in pairs(Domains) do
        if structureLists[domain.Owner] == nil then
            structureLists[domain.Owner] = FetchStructureList(domain.Owner)
        end

        ScanStructuresForDomain(domain, structureLists[domain.Owner])

        local budget = 0
        local jobs = DomainJobs(domain)
        -- Deterministic order: repair transitions first (they claim the
        -- worker cap and the tick budget ahead of slow rebuild/assist work),
        -- then position-sorted keys instead of arbitrary pairs() order
        -- (game_28252206: non-deterministic worker placement).
        local repairJobs, otherJobs = {}, {}
        for _, job in pairs(jobs) do
            if job.Kind == "repair" then
                table.insert(repairJobs, job)
            else
                table.insert(otherJobs, job)
            end
        end
        local function jobLess(a, b)
            if a.Pos[1] ~= b.Pos[1] then
                return a.Pos[1] < b.Pos[1]
            end
            if a.Pos[3] ~= b.Pos[3] then
                return a.Pos[3] < b.Pos[3]
            end
            return a.Key < b.Key
        end
        table.sort(repairJobs, jobLess)
        table.sort(otherJobs, jobLess)
        local function processList(list)
            for _, job in pairs(list) do
                if budget >= JobTickBudget then
                    JobsMetrics.BudgetHits = JobsMetrics.BudgetHits + 1
                    return false
                end
                budget = budget + 1
                ProcessJob(domain, job)
            end
            return true
        end
        if processList(repairJobs) then
            processList(otherJobs)
        end
    end

    JobsMetrics.Scans = JobsMetrics.Scans + 1
    ProcessPendingHomeMoves()

    -- One Sync event max per tick, and only when a lifecycle change happened.
    FlushJobsPublish()
end

function FindJobAnchorAt(domain, position)
    if type(domain) ~= "table" or type(position) ~= "table" then
        return false
    end

    local category = GetStructureCategory()
    if not category then
        return false
    end

    local list = FetchStructureList(domain.Owner)
    if not list then
        return false
    end

    local best = false
    local bestDist = 6.25 -- 2.5 m click radius
    for _, unit in pairs(list) do
        if IsEntity(unit) and not unit.Dead then
            local posRead, pos = pcall(function()
                return unit:GetPosition()
            end)
            if posRead and type(pos) == "table" and IsInsideBounds(domain, pos) then
                local builtRead, beingBuilt = pcall(function()
                    return unit:IsBeingBuilt()
                end)
                if builtRead and beingBuilt then
                    local dist = DistanceSquared2D(pos, position)
                    if dist <= bestDist then
                        best = unit
                        bestDist = dist
                    end
                end
            end
        end
    end

    return best
end

function TryJoinJobAnchor(domain, structure, unit)
    if structure == false or structure == nil then
        return false
    end
    if JobByUnit[unit] ~= nil then
        return false
    end
    if domain.JobWorkersCount >= JobWorkerCap then
        return false
    end

    local posRead, pos = pcall(function()
        return structure:GetPosition()
    end)
    if not posRead or type(pos) ~= "table" then
        return false
    end

    local bpId = false
    local bpRead, blueprint = pcall(function()
        return structure:GetBlueprint()
    end)
    if bpRead and type(blueprint) == "table" then
        bpId = blueprint.BlueprintId or false
    end

    local key = "assist:" .. tostring(structure.EntityId or PositionKey(pos))
    local job = CreateJob(domain, key, "assist", pos, bpId, structure, true)
    if not job then
        return false
    end
    if job.AnchorCounted ~= true then
        job.AnchorCounted = true
        JobsMetrics.AnchorCreated = JobsMetrics.AnchorCreated + 1
    end

    if job.WorkerCount >= MaxWorkersPerJob then
        return false
    end

    local freeOk = CheckFreeUnitState(unit, domain.Owner)
    if not freeOk then
        return false
    end

    local capabilityOk = JobCapabilityOk(job, unit)
    if not capabilityOk then
        return false
    end

    local pathRead, canPath = pcall(function()
        return unit:CanPathTo(job.Pos)
    end)
    if not pathRead or canPath == false then
        return false
    end

    return IssueJobOrder(domain, job, unit) == true
end

function ReleaseDomainJobs(domain)
    if type(domain) ~= "table" or type(domain.Jobs) ~= "table" then
        return
    end

    local keys = {}
    for key in pairs(domain.Jobs) do
        table.insert(keys, key)
    end
    for _, key in pairs(keys) do
        local job = domain.Jobs[key]
        local workers = {}
        for unit in pairs(job.Workers) do
            table.insert(workers, unit)
        end
        for _, unit in pairs(workers) do
            ReleaseJobWorker(domain, job, unit, false)
        end
        domain.Jobs[key] = nil
        if job.Kind == "rebuild" then
            ForgetModBuild(job.Pos)
        end
    end
    domain.JobWorkersCount = 0
    JobsDirty = true
end

function GetJobsMetrics()
    return JobsMetrics
end

function GetJobsSnapshot()
    return BuildJobsSnapshot()
end
