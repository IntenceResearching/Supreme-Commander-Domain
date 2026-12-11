-- Shared Sim-side domain state: rectangular boundaries, an explicit E3 roster,
-- and a narrowly gated one-shot move for explicitly selected free engineers.
-- This does not auto-recruit or run repair/build jobs.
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
local BoundaryTolerance = 0.01
-- FAF's shared command mapping uses commandType 2 for a normal Move order.
local MoveCommandType = 2
local MoveTargetTolerance = 0.05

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
        if type(IssueClearCommands) == "function" then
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
        PruneStaleMembers()
        PruneTrackedMoves()
        if not HasStaff() and not HasTrackedMoves() then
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

    local domain = {
        Id = NextDomainId,
        Owner = owner,
        Polygon = polygon,
        Area = area,
        Members = {},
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

local function IsEngineerOrSubcommander(unit)
    if not categories or not categories.ENGINEER then
        return false
    end

    local engineerCategories = categories.ENGINEER
    if categories.SUBCOMMANDER then
        engineerCategories = engineerCategories + categories.SUBCOMMANDER
    end

    return EntityCategoryContains(engineerCategories, unit)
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

local function CheckDomainMoveCandidate(unit, owner, domain, target)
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

        if IsPointInsidePolygon(currentPosition, domain.Polygon) then
            return false, "unit is already inside the domain"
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

    if type(IssueMove) ~= "function" or type(IssueClearCommands) ~= "function" then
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

function AssignSelected(data, selection)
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

    if type(SecureUnits) ~= "function" then
        WARN("Supreme Commander Domain E2: SecureUnits is unavailable; staffing request ignored")
        return
    end

    local ok, units = pcall(SecureUnits, selection)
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

    for _, unit in pairs(units) do
        if not seen[unit] then
            seen[unit] = true

            if IsEntity(unit) and not unit.Dead and unit.Army == owner
                and IsEngineerOrSubcommander(unit)
            then
                local previousId = EngineerDomainByUnit[unit]
                if previousId == domain.Id then
                    domain.Members[unit] = nil
                    EngineerDomainByUnit[unit] = nil
                    CancelOwnedMove(domain.Id, unit)
                    released = released + 1
                    changedDomains[domain.Id] = domain
                else
                    local previousDomain = previousId and Domains[previousId]
                    if previousDomain then
                        previousDomain.Members[unit] = nil
                        changedDomains[previousDomain.Id] = previousDomain
                    end
                    if previousId then
                        CancelOwnedMove(previousId, unit)
                    end

                    domain.Members[unit] = true
                    EngineerDomainByUnit[unit] = domain.Id
                    assigned = assigned + 1
                    changedDomains[domain.Id] = domain

                    local issued, moveReason = TryIssueDomainMove(domain, unit, position)
                    if issued then
                        moved = moved + 1
                    elseif moveReason == "unit is already inside the domain" then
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
        "Supreme Commander Domain E3: staffing updated for domain %d (assigned %d, released %d, moved %d, already inside %d, move skipped %d, ignored %d, total %d)",
        domain.Id,
        assigned,
        released,
        moved,
        alreadyInside,
        moveSkipped,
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

    Domains[domain.Id] = nil
    Publish({ Action = "remove", Id = domain.Id })
    LOG(string.format(
        "Supreme Commander Domain E2: removed rectangular domain %d for army %d",
        domain.Id,
        owner
    ))
end
