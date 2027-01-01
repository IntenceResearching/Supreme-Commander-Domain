-- Shared Sim-side domain state: rectangular boundaries, an explicit E3 roster,
-- a narrowly gated one-shot move for explicitly selected free engineers, and
-- tier-prioritised auto-recruit for domains without explicit staff. Repair and
-- build jobs are not implemented; blueprint-driven task capability gates for
-- them are exposed at the bottom of this file.
local SimUtils = import("/lua/SimUtils.lua")

local Domains = {}
local EngineerDomainByUnit = {}
-- v46: the move bookkeeping is a namespace, not a pile of locals: the Sim
-- chunk sits on Lua 5.0's 200-local ceiling and every helper here was one.
local Moves = { ByUnit = {} }
local NextDomainId = 1
-- Current scan-pass plan (see RosterTickSlice); false between passes.
local RosterCycle = false

-- Domain caps. The scan pass is spread over the 50-tick window and every
-- engine read is amortised per pass (see the performance block below), so the
-- mod-side cost of a domain is a handful of table lookups inside its own 1/10th
-- of the window rather than a share of one giant frame.
-- No cap on the number of domains: the player decides how many areas to mark.
-- Cost stays linear in domains (one scan slice each, memoised per pass), so a
-- careless player pays with frames, not with a hidden refusal.
local K = {}
K.RectangleVertexCount = 4
K.MinimumRectangleSideLength = 1
K.MinimumRectangleArea = 16
K.MinimumVertexSpacingSquared = 0.0625
-- A unit within this squared 2D distance of a move target counts as already
-- standing at it and does not receive a redundant order.
K.MoveTargetArriveDistanceSquared = 1.0
K.BoundaryTolerance = 0.01
-- FAF's shared command mapping uses commandType 2 for a normal Move order.
K.MoveCommandType = 2
K.MoveTargetTolerance = 0.05
-- Auto-recruit fills a domain up to this many members while it has no
-- explicit (manually assigned) staff, preferring the highest tech tier.
K.AutoRecruitTarget = 3

-- E4 job engine (JOBS.md): structure rebuild / assist / repair. Every piece of
-- job work runs on the RosterTick cadence (RosterTickIntervalTicks), never per
-- tick, and each bound below exists so mod-side cost stays fixed no matter how
-- much a player builds: one structure enumeration per owner per tick, O(4) AABB
-- bounds checks, a per-domain state budget, capped jobs and a capped journal.
K.RepairHealthThreshold = 0.95  -- structures below this hp ratio get a repair job
K.JobWorkerCap = 6  -- baseline job workers per domain (independent of AutoRecruitTarget)
K.MaxRebuildJobsPerDomain = 8  -- baseline active rebuild slots inside MaxJobsPerDomain
-- A perimeter wall row is drawn on the domain border, so half its segments sit
-- a few tenths of a metre outside the rectangle. Without a margin those cells
-- are never tracked, never repaired and never rebuilt (game_28256372: one wall
-- segment of a rebuilt line stayed destroyed). Two metres keeps the zone tight
-- while covering the widest structure skirt we care about.
K.DomainEdgeMargin = 2
K.ScanNoticeLogLimit = 12  -- bounded "why not rebuilt" notices per game
local ScanNoticesLogged = 0
K.BlueprintOrderLogLimit = 24  -- bounded blueprint provenance lines per game
K.MaxPendingRebuildsPerDomain = 512  -- backlog so large perimeter walls never lose destroyed segments
K.MaxWorkersPerRebuildJob = 4  -- escalation ceiling for rebuild / manual assist jobs
K.MaxWorkersPerRepairJob = 2  -- solo repair (1) with weak post-start assist (+1 max -> 2)
K.RepairStallWindowScans = 3  -- 3 scans (15s) of active stalled repair before +1 helper
K.RepairSlowAssistWindowScans = 6  -- 6 scans (30s) of continuous solo active repair before +1 helper
K.RebuildStallWindowScans = 1  -- 1 scan (5s) of stalled active build before +1 helper
K.RebuildAssistIntervalScans = 2  -- 2 scans (10s) of active build after all workers start before +1 helper
K.WorkerArriveRadiusSq = 100  -- fallback arrival radius (10 m) only for minimal mocks lacking GetFocusUnit
K.RebuildExactCellSnapSq = 0.25  -- 0.5 m exact-cell snap (strictly < 1.0 m adjacent 1x1 wall spacing)
K.RebuildDowngradeSnapSq = 1.0  -- 1.0 m snap only when upgrade-chain downgrade shifts skirt parity
-- v47 tier cascade: a rebuild asks for the building the domain lost, and only an
-- engineer that can place THAT blueprint gets it for the first two minutes - a
-- busy engineer of the right tier is worth waiting for. After that one tier lower
-- is allowed, then the next one every three minutes, and so on:
-- the order never silently disappears, it only waits its turn. An engineer that
-- can build a lower tier puts that up and the mod immediately orders the upgrade
-- back to the requested blueprint (the engine turns a build on an occupied cell
-- into an in-place upgrade); the job stays open until the asked-for building
-- stands on the cell.
-- One namespace instead of seven locals: the chunk sits on Lua 5.0's limit.
local Cascade = {
    FirstWaitScans = 24,      -- 24 scans (120 s) at the requested tier
    StepScans = 36,           -- +36 scans (180 s) for every tier lower
    MaxSkip = 8,              -- never walk more than the upgrade chain
    UpgradeAttempts = 6,      -- upgrade orders tried before the job waits quietly
    UpgradeRetryScans = 12,   -- 60 s between two upgrade attempts
    RungProbeScans = 2,       -- 10 s to see whether the engine took a rung
    PreemptAttempts = 3,      -- how often a walking order may be handed upward
    -- v53: a cell that swallows orders without ever growing a building (blocked
    -- ground, a structure the mod cannot see) is retried rarely instead of every
    -- pass - one cell in game_28266541.log took 258 build orders.
    FruitlessOrderCap = 24,
    FruitlessBackoffScans = 120,   -- ~ten minutes at the 5 s scan cadence
}

-- v67: shared, argument-only engine readers. A scan snapshots every structure
-- of every domain every 5 s; wrapping each raw engine read in
-- `pcall(function() return unit:GetHealth() end)` allocated a fresh closure
-- and upvalue per structure per pass (over 10 closures x 1000 structures x
-- 1440 passes in a two-hour match), churning FA's 32-bit Lua heap until a
-- routine allocation failed with "out of memory". Passing a shared function
-- and its arguments to pcall gives the exact same strict-globals safety with
-- no per-read allocation. Grouped in a table because the chunk is close to
-- Lua 5.0's 200-local ceiling.
Cascade.Read = {
    EntityId = function(unit) return unit.EntityId end,
    Position = function(unit) return unit:GetPosition() end,
    UnitBlueprint = function(unit) return unit:GetBlueprint() end,
    UnitBlueprintField = function(unit) return unit.Blueprint end,
    Health = function(unit) return unit:GetHealth(), unit:GetMaxHealth() end,
    BeingBuilt = function(unit) return unit:IsBeingBuilt() end,
    WorkProgress = function(unit) return unit:GetWorkProgress() end,
    Builder = function(unit) return unit.originalBuilder or unit.InitialBuilder or false end,
    CommandQueue = function(unit) return unit:GetCommandQueue() end,
    RallyPoint = function(unit) return unit:GetRallyPoint() end,
    GameTimeSeconds = function() return GetGameTimeSeconds() end,
    UnitLiveness = function(unit, owner)
        return IsEntity(unit) and not unit.Dead and (owner == nil or unit.Army == owner)
    end,
    BlueprintById = function(blueprintId)
        if type(__blueprints) ~= "table" then
            return false
        end
        return __blueprints[blueprintId] or __blueprints[string.lower(blueprintId)] or false
    end,
}

K.RebuildDroughtThresholdScans = 12  -- 12 scans (60s = 1 min) without a completed rebuild starts +1/5s cap ramp
K.MaxDynamicJobWorkerCap = 128  -- safety ceiling for dynamic 1:1 destroyed-building offer scaling
K.AbandonedBuildWaitScans = 3  -- 3 scans (15s) of zero progress after initial builder died before takeover
K.JobTickBudget = 8  -- baseline max job state transitions per domain per tick
K.MaxJobsPerDomain = 12  -- baseline cap on simultaneous active jobs per domain
K.ModJournalCap = 512  -- rebuild-journal entries (FIFO, bounded memory)
local JobCompletionPolicy = "centre"      -- after a job: "idle" or "centre" (walk home)
local PendingQueueToken = {}              -- sentinel when Issue* returns nil and queue _c_object is delayed

-- ---- Performance: scan spreading and engine-read memoisation ---------------
-- A scan pass (one logical 5 s tick) is executed as RosterSliceCount engine
-- slices of RosterSliceTicks ticks each, so 10 x 5 = the same 50-tick cadence
-- per domain while the work of a pass never lands in a single Sim frame.
-- Within a pass every repeated engine read is memoised (see Memo* below), and
-- a domain scan only ever touches its own structures through a shared
-- per-pass snapshot. Net effect: pass cost is O(structures + engineers) engine
-- calls instead of O(domains x structures) and is spread over 50 ticks.
K.RosterScanIntervalTicks = 50  -- one full scan per domain every 50 ticks (5 s)
K.RosterSliceCount = 10  -- engine slices per scan pass
-- Lazy pathing: unit:CanPathTo is a C++ navmesh query, so it is only asked for
-- the candidates that are actually about to receive an order.
K.MaxPathProbesPerJob = 3  -- bounded navmesh probes per job per pass
K.MaxPathProbesPerRecruit = 3  -- bounded navmesh probes per domain recruit per pass

-- The memo lives for exactly one scan pass: it is created when a pass starts
-- and dropped when the pass ends, so no unit state can ever leak between scans.
local Memo = false

local function NewMemo()
    return {
        StructuresByOwner = {},   -- owner -> array of { Unit = unit, Pos = position }
        Snapshot = {},            -- unit -> read-only structure snapshot for this pass
        EngineersByOwner = {},    -- owner -> engineer list (brain enumeration)
        FreeState = {},           -- unit -> { Ok, Reason } (valid for one pass)
        Position = {},            -- unit -> position table | false (cleared every slice)
        Blueprint = {},           -- unit -> blueprint table | false
        CategoryFlags = {},       -- unit -> { [hashKey] = boolean }
        Roles = {},               -- unit -> { Excluded, PureField, EngineerOrSub }
        TechTier = {},            -- unit -> tier number
        Faction = {},             -- unit -> faction category string
        CanBuild = {},            -- unit -> { [blueprintId] = true | false }
        Resolve = {},             -- unit -> { [blueprintId] = { Resolved, Hops } }
        UpgradesFrom = {},        -- childBp -> { [parentBp] = boolean }
        BuilderFocus = {},        -- owner -> builder focus tables (when under construction)
        RecruitCenters = {},      -- owner -> recruiting domains with their centres (v36)
        OpenWork = {},            -- domain id -> jobs that still need workers (v37)
        WorkScore = {},           -- unit -> domain id -> walk to its work (v37)
        ParkRank = {},            -- domain id -> member ranks for parking (v38)
        ParkShields = {},         -- domain id -> shield generators inside (v38)
        ArmyCanBuild = {},        -- owner -> blueprintId -> can anybody build it (v47)
    }
end

-- Nesting depth of MemoOpen/MemoClose pairs; a scan pass owns the memo from
-- its first slice to its last one.
local MemoDepth = 0

-- Returns true when this call is the one that created the memo, in which case
-- the caller must call MemoClose(opened) when its pass is over.
local function MemoOpen()
    if Memo == false then
        Memo = NewMemo()
        MemoDepth = 1
        return true
    end

    MemoDepth = MemoDepth + 1
    return false
end

local function MemoClose(opened)
    if MemoDepth > 0 then
        MemoDepth = MemoDepth - 1
    end

    if opened then
        Memo = false
        MemoDepth = 0
    end
end

-- Per-slice freshness: unit positions are cheap to re-read and drive the
-- candidate ordering, so they are refreshed on every slice. Everything else in
-- the memo is blueprint-derived or structure-derived and stays valid for the
-- whole pass; engineer free state is re-validated live right before an order is
-- issued and is dropped explicitly whenever the mod itself orders a unit.
local function MemoResetVolatile()
    if Memo ~= false then
        Memo.Position = {}
    end
end

local function MemoForgetFreeState(unit)
    if Memo ~= false then
        Memo.FreeState[unit] = nil
    end
end

-- Engine-registered commands (Issue*, unit methods) report type "cfunction" in
-- the FA Lua fork (see FAF lua/system/class.lua: "function" or "cfunction"),
-- so every availability check must accept both, or all orders are rejected.
local function IsEngineFunction(value)
    local valueType = type(value)
    return valueType == "function" or valueType == "cfunction"
end

-- FAF's Lua runtime does not expose math.huge; this generous limit also rejects infinities.
K.MaximumFiniteInput = 1000000000

local function IsFiniteNumber(value)
    return type(value) == "number"
        and value == value
        and value >= -K.MaximumFiniteInput
        and value <= K.MaximumFiniteInput
end

-- v71: the army is the one the UI asks for (the focus army, which changes with
-- the cheat-menu switch), and the engine still has to allow it: OkayToMessWithArmy
-- is the check. Without a requested army the command source is used as before.
local function GetRequestingArmy(data)
    local army = SimUtils.GetCurrentCommandSourceArmy()
    if type(data) == "table" and IsFiniteNumber(data.Army) then
        army = data.Army
    end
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
    if type(points) ~= "table" or table.getn(points) ~= K.RectangleVertexCount then
        return false
    end

    local minX = false
    local maxX = false
    local minZ = false
    local maxZ = false

    for index = 1, K.RectangleVertexCount do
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

    if maxX - minX < K.MinimumRectangleSideLength
        or maxZ - minZ < K.MinimumRectangleSideLength
    then
        return false
    end

    local seenCorners = {}
    for index = 1, K.RectangleVertexCount do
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
    if math.abs(Orientation(a, b, point)) > K.BoundaryTolerance then
        return false
    end

    return point[1] >= math.min(a[1], b[1]) - K.BoundaryTolerance
        and point[1] <= math.max(a[1], b[1]) + K.BoundaryTolerance
        and point[3] >= math.min(a[3], b[3]) - K.BoundaryTolerance
        and point[3] <= math.max(a[3], b[3]) + K.BoundaryTolerance
end

local function SegmentsIntersect(a, b, c, d)
    local abC = Orientation(a, b, c)
    local abD = Orientation(a, b, d)
    local cdA = Orientation(c, d, a)
    local cdB = Orientation(c, d, b)

    local abCrosses = (abC > K.BoundaryTolerance and abD < -K.BoundaryTolerance)
        or (abC < -K.BoundaryTolerance and abD > K.BoundaryTolerance)
    local cdCrosses = (cdA > K.BoundaryTolerance and cdB < -K.BoundaryTolerance)
        or (cdA < -K.BoundaryTolerance and cdB > K.BoundaryTolerance)

    if abCrosses and cdCrosses then
        return true
    end

    return (math.abs(abC) <= K.BoundaryTolerance and IsPointOnSegment(c, a, b))
        or (math.abs(abD) <= K.BoundaryTolerance and IsPointOnSegment(d, a, b))
        or (math.abs(cdA) <= K.BoundaryTolerance and IsPointOnSegment(a, c, d))
        or (math.abs(cdB) <= K.BoundaryTolerance and IsPointOnSegment(b, c, d))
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

        if math.abs(Orientation(previous, current, following)) <= K.BoundaryTolerance
            and directionsOverlap > K.BoundaryTolerance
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
    if rawCount ~= K.RectangleVertexCount or not IsAxisAlignedRectangle(data.Polygon) then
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
        if not previous or DistanceSquared2D(previous, normalizedPoint) >= K.MinimumVertexSpacingSquared then
            table.insert(polygon, normalizedPoint)
        end
    end

    local count = table.getn(polygon)
    if count >= 3 and DistanceSquared2D(polygon[1], polygon[count]) < K.MinimumVertexSpacingSquared then
        -- Keep the sequence dense so table.getn is well-defined in FAF Lua.
        local trimmedPolygon = {}
        for index = 1, count - 1 do
            table.insert(trimmedPolygon, polygon[index])
        end
        polygon = trimmedPolygon
        count = count - 1
    end

    if count ~= K.RectangleVertexCount then
        return false
    end

    local area = GetSignedArea(polygon)
    if math.abs(area) < K.MinimumRectangleArea or not IsSimplePolygon(polygon) then
        return false
    end

    return polygon, math.abs(area)
end

local function CountMembers(domain)
    local count = 0
    for _ in pairs(domain.Members or {}) do
        count = count + 1
    end
    return count
end

local function HasExplicitStaff(domain)
    return next(domain.ExplicitMembers or {}) ~= nil
end

--- v33 cold / hot domain. A fresh domain is cold: it draws slightly whiter
--- borders, never hires engineers and never works on its own - it only records
--- what was destroyed. It starts working when the player assigns an engineer by
--- hand ("postponed until an engineer is assigned") or when it is switched to
--- hot, where everything runs as before.
local function CanWorkDomain(domain)
    return domain.Active == true or HasExplicitStaff(domain)
end

local function IsAutoRecruitAllowed(domain)
    -- PLAN: explicit (manually assigned) staff separates manual intent from
    -- auto-recruit; auto-fill runs only while no explicit member remains. The
    -- v32 Staff button restores the manual entry point without touching this
    -- rule: a pinned roster is the player's, an empty one is hired for you.
    -- v33: only a hot domain asks for engineers at all; a cold one never does.
    if domain.Active ~= true then
        return false
    end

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
            StaffTarget = K.AutoRecruitTarget,
            Active = domain.Active and true or false,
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

-- [DESYNC-TRACE] Почему это существует.
--
-- Проверено по логам обеих игр 28353500 и 28353558: сим-решения мода у обоих
-- клиентов совпадают строка в строку вплоть до beat, на котором движок нашёл
-- расхождение контрольных сумм (`Checksum for beat 6350 mismatched`). Значит
-- расхождение создаёт то, что мод делает в сим-слое БЕЗ строки в логе: выдача
-- приказа, снятие приказа, восстановление очереди завода, вызов моста PSG.
-- Такую разницу нельзя установить по логу постфактум - её надо писать.
--
-- Поэтому каждое изменение сим-состояния, которое мод делает через движок,
-- сопровождается одной строкой с ТИКОМ движка, а раз в проход (5 с) пишется
-- сводка: сколько событий за проход, их хеш и хеш состояния, которое мод видит
-- (позиции, hp, прогресс, очереди). Два клиента одной игры пишут эти строки
-- одинаково, пока одинаково симулируют; первая разошедшаяся строка `trace-pass`
-- даёт точный проход и разошедшийся хеш, а соседние строки `order`/`clear`/
-- `queue`/`psg` - конкретное действие и конкретный юнит.
--
-- Стоимость: одна строка на приказ (приказов единицы за проход) и одна строка
-- на проход. Геймплей не меняется: трасса только читает состояние и пишет лог.
--
-- Локальные переменные: Lua 5.0 держит 200 на чанк, файл уже близок к пределу,
-- поэтому всё состояние трассы живёт полями таблицы Trace (один local).
-- Счётчик прохода передаётся в Trace.Pass явно (JobsTickCounter объявлен ниже),
-- а источник тика выбирается один раз в Trace.ResolveTick.
local Trace = {
    Pass = 0,
    Events = 0,        -- events in the current pass
    Hash = 5381,       -- rolling hash of the current pass
    Lines = 0,         -- order/clear lines written in the whole match
    LineCap = 4000,    -- hard cap: a game log never grows because of this
    Capped = false,
    Passes = 0,        -- passes summarised
    Hashed = 0,        -- events hashed in the whole match
    StateHash = 5381,  -- rolling hash of the state seen during the current pass
    StateCount = 0,    -- pieces hashed into StateHash
}

-- [DESYNC-TRACE] источник тика. В сим-слое `GameTick` НЕ существует: это
-- UI-глобал (FAF engine/Sim.lua: «GetGameTick() — Sim only: the UI uses
-- GameTick»). Игра 28353737 это подтвердила: и проба, и трасса получали
-- `access to nonexistent global variable "GameTick"` и писали tick=-1.
-- Поэтому читаем GetGameTick(), а если его нет — GetGameTimeSeconds()*10 (тот же
-- сим-таймер, тоже одинаковый у клиентов), и только потом -1.
Trace.TickSource = false   -- false = не выбран, "tick" / "seconds" / "none"

function Trace.ResolveTick()
    if Trace.TickSource ~= false then
        return Trace.TickSource
    end

    Trace.TickSource = "none"

    local envOk, env = pcall(getfenv)
    local reader = false
    if envOk and type(env) == "table" then
        local ok, value = pcall(rawget, env, "GetGameTick")
        if ok then
            reader = value
        end
    end
    if IsEngineFunction(reader) then
        Trace.TickSource = "tick"
    else
        local ok, value = pcall(function()
            return GetGameTick
        end)
        if ok and IsEngineFunction(value) then
            Trace.TickSource = "tick"
        end
    end

    if Trace.TickSource == "none" then
        local seconds = false
        if envOk and type(env) == "table" then
            local ok, value = pcall(rawget, env, "GetGameTimeSeconds")
            if ok then
                seconds = value
            end
        end
        if not IsEngineFunction(seconds) then
            local ok, value = pcall(function()
                return GetGameTimeSeconds
            end)
            if ok then
                seconds = value
            end
        end
        if IsEngineFunction(seconds) then
            Trace.TickSource = "seconds"
        end
    end

    -- One line per match: which clock the two logs are compared on.
    Trace.Banner("clock", Trace.TickSource)

    return Trace.TickSource
end

--- A one-off trace line that keeps the uniform field shape
--- (`pass= tick= kind u= t= n=`), so every consumer of the log sees one format.
--- Not counted against Trace.LineCap: these lines are rare and always matter.
function Trace.Banner(kind, note)
    pcall(LOG, string.format(
        "[DESYNC-TRACE] pass=%d tick=%d %s u=- t=- n=%s",
        Trace.Pass,
        Trace.Tick(),
        tostring(kind),
        Trace.Text(note)
    ))
    return true
end

--- The engine tick of an event, or -1 when the match has no readable clock.
--- `seconds*10` keeps every event on the same 0.1 s grid as a real tick, so a
--- comparison between clients is unaffected by which source was available.
function Trace.Tick()
    local source = Trace.ResolveTick()
    if source == "tick" then
        local ok, tick = pcall(function()
            return GetGameTick()
        end)
        if ok and type(tick) == "number" then
            return tick
        end
        return -1
    end
    if source == "seconds" then
        local ok, seconds = pcall(function()
            return GetGameTimeSeconds()
        end)
        if ok and type(seconds) == "number" then
            return math.floor(seconds * 10 + 0.5)
        end
    end

    return -1
end

function Trace.Text(value)
    if type(value) == "number" then
        return string.format("%.1f", value)
    end
    if type(value) == "string" then
        return value
    end
    if type(value) == "boolean" then
        return value and "1" or "0"
    end

    return "-"
end

--- Shared reader so that reading an id never allocates a closure per call
--- (tests/test_memory_pressure.py counts distinct pcall functions per pass).
function Trace.ReadId(unit)
    return unit.EntityId
end

function Trace.UnitId(unit)
    if unit == nil or unit == false then
        return "-"
    end

    local ok, id = pcall(Trace.ReadId, unit)
    if ok and id ~= nil then
        return tostring(id)
    end

    return "?"
end

function Trace.HashText(value, text)
    local index = 1
    while index <= string.len(text) do
        value = math.mod(value * 33 + string.byte(text, index), 2147483647)
        index = index + 1
    end

    return value
end

function Trace.Mix(text)
    local ok, hash = pcall(Trace.HashText, Trace.Hash, text)
    if ok and type(hash) == "number" then
        Trace.Hash = hash
    end
    Trace.Events = Trace.Events + 1
    Trace.Hashed = Trace.Hashed + 1
end

--- One event of the mod's own Sim trace: what was done, to whom, with which
--- target. `kind` is a stable word (move / order / clear / queue / restore /
--- assist / upgrade / veto / psg), `target` is a unit, a position or false, and
--- `note` is deterministic free text. Never raises and never allocates a closure:
--- it runs inside the scan pass.
function Trace.Note(kind, unit, target, note)
    local targetText = "-"
    if type(target) == "table" then
        if type(target[1]) == "number" then
            targetText = Trace.Text(target[1]) .. ":" .. Trace.Text(target[3])
        else
            targetText = "u" .. Trace.UnitId(target)
        end
    end

    local text = string.format(
        "[DESYNC-TRACE] pass=%d tick=%d %s u=%s t=%s n=%s",
        Trace.Pass,
        Trace.Tick(),
        tostring(kind),
        Trace.UnitId(unit),
        targetText,
        Trace.Text(note)
    )
    Trace.Mix(text)

    if Trace.Lines < Trace.LineCap then
        Trace.Lines = Trace.Lines + 1
        pcall(LOG, text)
    elseif not Trace.Capped then
        Trace.Capped = true
        pcall(LOG, string.format(
            "[DESYNC-TRACE] pass=%d tick=%d trace-capped u=- t=- n=%d lines; per-pass hashes continue",
            Trace.Pass,
            Trace.Tick(),
            Trace.Lines
        ))
    end

    return true
end

function Trace.StartPass(pass)
    Trace.Pass = pass or 0
    Trace.Events = 0
    Trace.Hash = 5381
end

local function IsMoveCommand(command)
    return type(command) == "table"
        and command.commandType == K.MoveCommandType
        and IsFiniteNumber(command.x)
        and IsFiniteNumber(command.z)
end

local function IsMoveTargetCommand(command, position)
    return IsMoveCommand(command)
        and math.abs(command.x - position[1]) <= K.MoveTargetTolerance
        and math.abs(command.z - position[3]) <= K.MoveTargetTolerance
end

function Moves.IsTracked(command, record)
    return record.Token ~= nil
        and IsMoveTargetCommand(command, record.Position)
        and command._c_object == record.Token
end

function Moves.ReadQueue(unit)
    local ok, queue = pcall(Cascade.Read.CommandQueue, unit)
    if not ok or type(queue) ~= "table" then
        return false
    end

    return queue
end

function Moves.Has(unit)
    return Moves.ByUnit[unit] ~= nil
end

--- v46: an engineer walking to the parking spot this mod sent it to is free.
---
--- The walk is *our* order, not a player's: the unit is not idle and its queue
--- holds one move, so the free-unit check used to reject it for the whole walk
--- ("unit is not idle", "unit has existing queued orders"). Fifteen engineers
--- sent home to the domes were therefore unavailable exactly while they walked,
--- and a job appearing in that window got nobody. Now a unit whose only order is
--- that tracked move counts as free, and the move is cancelled right before the
--- job order replaces it.
function Moves.OnlyOwn(unit)
    local record = Moves.ByUnit[unit]
    if record == nil then
        return false
    end

    local queue = Moves.ReadQueue(unit)
    if not queue then
        return false
    end

    return table.getn(queue) == 1 and Moves.IsTracked(queue[1], record)
end

function Moves.Cancel(domainId, unit)
    local record = Moves.ByUnit[unit]
    if not record or record.DomainId ~= domainId then
        return true
    end

    local queue = Moves.ReadQueue(unit)
    if not queue then
        Moves.ByUnit[unit] = nil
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
        Moves.ByUnit[unit] = nil
        return true
    end

    if queueCount == 1 and Moves.IsTracked(queue[1], record) then
        if IsEngineFunction(IssueClearCommands) then
            local ok, errorMessage = pcall(IssueClearCommands, { unit })
            Moves.ByUnit[unit] = nil
            if ok then
                Trace.Note("clear", unit, record.Position, "domain-move")
                return true
            end

            WARN("Supreme Commander Domain E3: could not clear the sole tracked domain move: " .. tostring(errorMessage))
            return false
        end

        Moves.ByUnit[unit] = nil
        WARN("Supreme Commander Domain E3: IssueClearCommands is unavailable; preserving the tracked move")
        return false
    end

    -- IssueClearCommands would also erase unrelated player orders here.
    Moves.ByUnit[unit] = nil
    WARN(string.format(
        "Supreme Commander Domain E3: preserved unit %s queue because the domain move is not its sole unchanged command",
        tostring(unit.EntityId or "unknown")
    ))
    return false
end

function Moves.Prune()
    for unit, record in pairs(Moves.ByUnit) do
        local ok, valid = pcall(function()
            return IsEntity(unit) and not unit.Dead and unit.Army == record.Owner
        end)
        if not ok or not valid then
            Moves.ByUnit[unit] = nil
        else
            local queue = Moves.ReadQueue(unit)
            if queue then
                local found = false
                for index = 1, table.getn(queue) do
                    if Moves.IsTracked(queue[index], record) then
                        found = true
                        break
                    end
                end
                if not found then
                    Moves.ByUnit[unit] = nil
                end
            end
        end
    end
end

function Moves.Any()
    return next(Moves.ByUnit) ~= nil
end

local RosterMonitorActive = false

--- v34: everything the roster watchdog needs lives in one table. The main chunk
--- of this file already sits on the Lua 5.0 limit of 200 locals, so new state
--- cannot simply be another `local`.
local RosterWatch = {
    LastTick = 0,           -- v19 watchdog heartbeat
    StaleTicks = K.RosterScanIntervalTicks * 6,
    Misses = 0,             -- slices in a row without a readable tick
    MissLimit = 6,          -- about three seconds of a dead simulation
    Teardown = false,       -- the scan thread bowed out for good
    TickFallbackOff = false,-- the Sim tick global already refused a plain read
    -- v67: FA's 32-bit Lua heap tops out near 1.5 GB. When the engine reports
    -- "out of memory" the mod must stop allocating pass memos and scan threads
    -- immediately; retrying every 5 s only adds failed allocations on top of
    -- the exhausted heap and hastens the process-wide ACCESS_VIOLATION.
    OomPaused = false,
    OomPauseUntil = false,
    OomPauseClock = false,  -- "tick" or "seconds", matching OomPauseUntil
    OomCooldownTicks = 600, -- ~60 s before a user action may re-arm the scan
    OomCooldownSeconds = 60,
}

local ReportScanError = false     -- defined with JobsMetrics; forward declared

-- [DESYNC-FIX Z1] Полный порядок для компараторов table.sort в сим-слое. Ключи
-- идут по возрастанию: EntityId, затем позиция (x, z), затем BlueprintId там,
-- где он есть. nil — после заданных, симметрично с обеих сторон. Полное
-- равенство даёт 0 (false в обе стороны). tostring(unit) не используется: его
-- значение процессо-зависимо (REPORT.md §4.2, [код]).
local function CompareNilLast(a, b)
    if a == b then
        return 0
    end
    if a == nil then
        return 1
    end
    if b == nil then
        return -1
    end
    if a < b then
        return -1
    end
    return 1
end

local function ComparePosition(pa, pb)
    if not pa and not pb then
        return 0
    end
    if not pa then
        return 1
    end
    if not pb then
        return -1
    end
    local c = CompareNilLast(pa[1], pb[1])
    if c ~= 0 then
        return c
    end
    return CompareNilLast(pa[3], pb[3])
end

local function CompareEntityOrder(idA, posA, idB, posB)
    local c = CompareNilLast(idA, idB)
    if c ~= 0 then
        return c
    end
    return ComparePosition(posA, posB)
end

--- Matches the engine's Lua allocation failure without allocating a lowercased
--- copy of the message (under OOM even a short temporary string can fail).
RosterWatch.IsOom = function(err)
    return type(err) == "string"
        and string.find(err, "out of memory", 1, true) ~= nil
end

--- Reads a global without going through the strict-globals metatable.
--- game_28259025 (v32) ended with 111 "access to nonexistent global variable
--- GameTick" reports: after the match closed, every plain read of the vanished
--- global raised, and the engine writes every raise to the log even when a
--- pcall contains it. rawget never triggers that metatable, so a torn-down
--- simulation stays quiet.
RosterWatch.ReadRawGlobal = function(name)
    local ok, value = pcall(function()
        return rawget(getfenv(), name)
    end)
    if ok then
        return value
    end

    return nil
end

--- v75: в сим-слое тик читается ТОЛЬКО через GetGameTick(). FAF
--- engine/Sim.lua: «Returns the current game tick, which stops while the game is
--- paused. Sim only: the UI uses GameTick». Глобал `GameTick` в сим-слое не
--- существует никогда, поэтому прежний сторож (v19/v34) был слеп во всех играх:
--- ReadRawGlobal("GameTick") всегда nil, единственное обычное чтение всегда давало
--- raise, после чего TickFallbackOff выключал фолбэк навсегда. Следствия, видные
--- в логе игры 28353737: LastTick оставался 0, значит Misses не считался (детектор
--- конца матча не работал), а сторож «поток сканирования умер» сравнивал
--- tick - LastTick только когда tick есть, то есть никогда.
RosterWatch.ReadTick = function()
    -- Читается каждый слайс, а не кэшируется: движок снимает сим-API вместе с
    -- симуляцией, и именно это - признак конца матча (v34). Кэш сделал бы
    -- детектор слепым, как это и случилось с глобалом `GameTick`.
    local reader = RosterWatch.ReadRawGlobal("GetGameTick")
    if not IsEngineFunction(reader) then
        if RosterWatch.TickFallbackOff then
            return false
        end

        -- Глобал может быть за метатаблицей строгих глобалов: тогда обычное
        -- чтение работает, но отсутствующий глобал даёт raise. Один raise на
        -- матч - предел (game_28259025: 111 записей в логе).
        local ok, value = pcall(function()
            return GetGameTick
        end)
        if ok and IsEngineFunction(value) then
            reader = value
        else
            RosterWatch.TickFallbackOff = true
            return false
        end
    end

    local ok, tick = pcall(reader)
    if ok and type(tick) == "number" and tick >= 0 then
        return tick
    end

    return false
end

--- v34: the match is gone (game over, teardown or a restart in progress), so
--- the scan thread stops instead of touching units of a corpse. LOG itself may
--- already be unavailable at teardown, hence the pcall.
RosterWatch.StopForTeardown = function()
    RosterMonitorActive = false
    RosterCycle = false
    RosterWatch.Misses = 0
    RosterWatch.Teardown = true
    pcall(function()
        LOG("Supreme Commander Domain E4: simulation ended; roster monitor stopped")
    end)
end

local function HasStaff()
    for _, domain in pairs(Domains) do
        if next(domain.Members) then
            return true
        end
    end

    return false
end

local function PruneStaleMembersFor(domain)
    local changed = false

    for unit in pairs(domain.Members) do
        local ok, valid = pcall(Cascade.Read.UnitLiveness, unit, domain.Owner)
        if not ok or not valid then
            domain.Members[unit] = nil
            domain.ExplicitMembers[unit] = nil
            domain.AutoExcluded[unit] = nil
            if EngineerDomainByUnit[unit] == domain.Id then
                EngineerDomainByUnit[unit] = nil
            end
            changed = true
        end
    end

    -- v67: AutoExcluded holds engineers that are deliberately NOT in Members
    -- (a released auto-recruit or one moved to another domain). A dead one was
    -- never visited by the loop above and stayed in the table for the whole
    -- match, keeping its unit table - and FAF's per-unit callback table - alive.
    -- EngineerDomainByUnit is pruned by the same liveness rule so no dead unit
    -- can linger as a domain reservation either.
    for unit in pairs(domain.AutoExcluded or {}) do
        local ok, valid = pcall(Cascade.Read.UnitLiveness, unit, domain.Owner)
        if not ok or not valid then
            domain.AutoExcluded[unit] = nil
        end
    end
    for unit, domainId in pairs(EngineerDomainByUnit) do
        if domainId == domain.Id then
            local ok, valid = pcall(Cascade.Read.UnitLiveness, unit)
            if not ok or not valid then
                EngineerDomainByUnit[unit] = nil
            end
        end
    end

    return changed
end

local function PruneStaleMembers()
    for _, domain in pairs(Domains) do
        if PruneStaleMembersFor(domain) then
            PublishStaff(domain)
        end
    end
end

-- One scan pass is spread over RosterSliceCount engine ticks: every domain is
-- still revisited exactly once per RosterScanIntervalTicks (5 s), but the Sim
-- never has to run the whole roster + job engine in a single frame.
local RosterSliceTicks = math.floor(K.RosterScanIntervalTicks / K.RosterSliceCount)
if RosterSliceTicks < 1 then
    RosterSliceTicks = 1
end

local function MonitorRoster()
    while RosterMonitorActive and not RosterWatch.OomPaused do
        for sliceIndex = 0, K.RosterSliceCount - 1 do
            if not RosterMonitorActive or RosterWatch.OomPaused then
                RosterCycle = false
                Memo = false
                MemoDepth = 0
                return
            end

            local ok, err = pcall(RosterTickSlice, sliceIndex)
            if not ok then
                -- Contain the failure: drop the broken pass memo and start a
                -- fresh pass, but keep the monitor thread alive.
                RosterCycle = false
                Memo = false
                MemoDepth = 0
                if ReportScanError then
                    local oom = RosterWatch.IsOom(err)
                    -- Avoid building the slice label at all under OOM.
                    pcall(ReportScanError,
                        oom and "out of memory" or ("roster slice " .. tostring(sliceIndex)),
                        err)
                end
                if RosterWatch.OomPaused then
                    return
                end
            end

            local tick = RosterWatch.ReadTick()
            if tick then
                RosterWatch.LastTick = tick
                RosterWatch.Misses = 0
            else
                if RosterWatch.LastTick > 0 then
                    RosterWatch.Misses = RosterWatch.Misses + 1
                end
                if RosterWatch.Misses >= RosterWatch.MissLimit then
                    -- v34: no tick for six slices means there is nothing left to
                    -- scan. Reading units now is what raised 137 GetHealth
                    -- errors in game_28259025 right before the crash report.
                    RosterWatch.StopForTeardown()
                    return
                end
            end

            WaitTicks(RosterSliceTicks)
        end

        -- The monitor stays alive while any domain exists so auto-recruit can
        -- top up after later deaths or newly freed engineers; it stops once
        -- every domain is gone and no tracked move remains.
        if next(Domains) == nil and not Moves.Any() then
            RosterMonitorActive = false
            RosterCycle = false
        end
    end
end

local function EnsureRosterMonitor()
    -- v67: after an engine OOM the scan stays paused until enough sim time has
    -- passed for the GC to release the heap. The clock is read without raising
    -- under strict globals; without a clock the scan stays paused for safety.
    if RosterWatch.OomPaused then
        local now = false
        if RosterWatch.OomPauseClock == "tick" then
            local probeOk, tick = pcall(RosterWatch.ReadTick)
            if probeOk then
                now = tick
            end
        elseif RosterWatch.OomPauseClock == "seconds" then
            local probeOk, seconds = pcall(Cascade.Read.GameTimeSeconds)
            if probeOk and type(seconds) == "number" then
                now = seconds
            end
        end
        if not now or not RosterWatch.OomPauseUntil or now < RosterWatch.OomPauseUntil then
            return
        end
        RosterWatch.OomPaused = false
        RosterWatch.OomPauseUntil = false
        RosterWatch.OomPauseClock = false
    end

    local currentTick = RosterWatch.ReadTick()
    if currentTick then
        -- A readable tick re-arms the monitor: a stop that was not a teardown
        -- heals itself on the next user action.
        RosterWatch.Teardown = false
    elseif RosterWatch.Teardown or RosterWatch.LastTick > 0 then
        -- v34: the tick disappeared together with the simulation. Forking
        -- another scan thread here is exactly what flooded the v32 log.
        RosterWatch.StopForTeardown()
        return
    end

    if RosterMonitorActive then
        -- Watchdog: a thread that died without clearing the flag used to stop
        -- every later scan (and therefore every rebuild) for the rest of the
        -- match. If the heartbeat is stale, restart the monitor.
        local tick = currentTick
        if tick and RosterWatch.LastTick > 0
            and (tick - RosterWatch.LastTick) > RosterWatch.StaleTicks
        then
            if ReportScanError then
                ReportScanError(
                    "roster monitor",
                    "no scan for " .. tostring(tick - RosterWatch.LastTick) .. " ticks; restarting"
                )
            end
            RosterMonitorActive = false
            RosterCycle = false
        else
            return
        end
    end

    RosterMonitorActive = true
    RosterCycle = false
    RosterWatch.Misses = 0
    RosterWatch.LastTick = currentTick or 0
    ForkThread(MonitorRoster)
end

function Create(data)
    local owner = GetRequestingArmy(data)
    if not owner then
        return
    end

    local polygon, area = ReadRectangle(data)
    if not polygon or not area then
        LOG(string.format("Supreme Commander Domain E2: rejected invalid rectangle from army %d", owner))
        return
    end

    -- Precomputed axis-aligned bounds: domains are validated rectangles, so
    -- the AABB is exact and structure containment checks cost four compares.
    local minX = K.MaximumFiniteInput
    local maxX = -K.MaximumFiniteInput
    local minZ = K.MaximumFiniteInput
    local maxZ = -K.MaximumFiniteInput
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
        -- v33: cold by default. A cold domain records destroyed structures and
        -- waits; a hot domain hires and works automatically. `Active` in the
        -- create payload is only used by tests and by save-game style callers.
        Active = (type(data) == "table" and data.Active == true) or false,
        AutoExcluded = {},
        Jobs = {},                  -- key -> job record (E4)
        PendingRebuilds = {},       -- FIFO backlog of vanished structures awaiting a rebuild slot
        Structures = {},            -- unit -> snapshot record (E4)
        CompletedPositions = {},    -- position key -> a finished building stood here
        CompletedPositionsCount = 0,
        UnfinishedVanishLogs = 0,   -- bounded diagnostics for skipped vanishes
        UnmarkedLossLogs = 0,       -- bounded diagnostics for losses with no demolition record
        IgnoredStructures = {},     -- external builds we deliberately skip
        JobWorkersCount = 0,        -- sum of workers across this domain's jobs
        RebuildDroughtStartTick = false, -- first scan tick of current rebuild drought
        RebuildDroughtBonus = 0,    -- +1/5s extra worker offer cap accumulated after 1 min drought
        LastLoggedWorkerCap = K.JobWorkerCap,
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

local ResolveBuildableBlueprint
local FetchStructureList
local CollectOwnerStructures
local ReadStructureSnapshot
local NoteReject
local FreeRejectClass

local function GetUnitBlueprintTable(unit)
    if type(unit) ~= "table" and type(unit) ~= "userdata" then
        return false
    end

    -- Blueprints are immutable, so one read per unit per pass is enough even
    -- when dozens of domains and jobs inspect the same engineer.
    if Memo ~= false then
        local cached = Memo.Blueprint[unit]
        if cached ~= nil then
            return cached
        end
    end

    if IsEngineFunction(unit.GetBlueprint) then
        local ok, bp = pcall(Cascade.Read.UnitBlueprint, unit)
        if ok and type(bp) == "table" then
            return bp
        end
    end

    local ok, bp = pcall(Cascade.Read.UnitBlueprintField, unit)
    if ok and type(bp) == "table" then
        return bp
    end

    return false
end

local function UnitHasCategoryFlag(unit, catValue, hashKey)
    local flags = false
    if Memo ~= false then
        flags = Memo.CategoryFlags[unit]
        if flags == nil then
            flags = {}
            Memo.CategoryFlags[unit] = flags
        elseif flags[hashKey] ~= nil then
            return flags[hashKey]
        end
    end

    local matched = false
    if catValue ~= nil then
        local ok, value = pcall(EntityCategoryContains, catValue, unit)
        if ok and value then
            matched = true
        end
    end

    if not matched then
        local bp = GetUnitBlueprintTable(unit)
        if bp and type(bp.CategoriesHash) == "table" and bp.CategoriesHash[hashKey] then
            matched = true
        end
    end

    if flags ~= false then
        flags[hashKey] = matched
    end

    return matched
end

-- FAF blueprints give categories.ENGINEER to ACUs (URL0001: COMMAND), Cybran
-- Hives (XRB0104: STRUCTURE + ENGINEERSTATION), and UEF shoulder/Kennel drones
-- (UEA0001 / XEA3204: POD). None of those may ever be pulled into domain staff
-- or job queues (game_28255170: Domain 1 auto-recruited the player's ACU).
local function IsExcludedNonFieldUnit(unit)
    local roles = false
    if Memo ~= false then
        roles = Memo.Roles[unit]
        if roles == nil then
            roles = {}
            Memo.Roles[unit] = roles
        elseif roles.Excluded ~= nil then
            return roles.Excluded
        end
    end

    local cats = categories or {}
    local excluded = UnitHasCategoryFlag(unit, cats.COMMAND, "COMMAND")
        or UnitHasCategoryFlag(unit, cats.STRUCTURE, "STRUCTURE")
        or UnitHasCategoryFlag(unit, cats.ENGINEERSTATION, "ENGINEERSTATION")
        or UnitHasCategoryFlag(unit, cats.POD, "POD")
        or UnitHasCategoryFlag(unit, cats.DUMMYUNIT, "DUMMYUNIT")

    if roles ~= false then
        roles.Excluded = excluded
    end

    return excluded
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

-- Manual Staff assignment and general task gates allow mobile engineers plus
-- manually selected SACUs, while still blocking ACUs, Hives/Kennels and Pods.
local function IsEngineerOrSubcommander(unit)
    local roles = false
    if Memo ~= false then
        roles = Memo.Roles[unit]
        if roles ~= nil and roles.EngineerOrSub ~= nil then
            return roles.EngineerOrSub
        end
    end

    local passed = true
    if IsExcludedNonFieldUnit(unit) then
        passed = false
    else
        local engineerCategory = GetEngineerCategory()
        if not engineerCategory then
            passed = false
        else
            passed = EntityCategoryContains(engineerCategory, unit) and true or false
        end
    end

    if roles ~= false then
        if roles == nil then
            roles = {}
            Memo.Roles[unit] = roles
        end
        roles.EngineerOrSub = passed
    end

    return passed
end

-- Auto-recruit and automatic unstaffed job hiring strictly target real mobile
-- field engineers (never SACUs / SUBCOMMANDER, ACUs, structures or pods).
local function IsPureFieldEngineer(unit)
    local roles = false
    if Memo ~= false then
        roles = Memo.Roles[unit]
        if roles ~= nil and roles.PureField ~= nil then
            return roles.PureField
        end
    end

    local passed = true
    if IsExcludedNonFieldUnit(unit) then
        passed = false
    elseif categories and UnitHasCategoryFlag(unit, categories.SUBCOMMANDER, "SUBCOMMANDER") then
        passed = false
    elseif not categories or not categories.ENGINEER then
        passed = false
    else
        passed = EntityCategoryContains(categories.ENGINEER, unit) and true or false
    end

    if roles ~= false then
        if roles == nil then
            roles = {}
            Memo.Roles[unit] = roles
        end
        roles.PureField = passed
    end

    return passed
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

local function CheckFreeUnitState(unit, owner, forceLive)
    -- The pass memo is keyed by unit: a nil unit would raise "table index is
    -- nil" on the memo write below. Before v19 that error escaped the whole
    -- roster slice and permanently stopped rebuilds (game_28256065, 00:14).
    if unit == nil then
        return false, "unit is unavailable"
    end

    -- Scanning memoises the free state for the duration of one pass so a job
    -- never re-reads the queue of the whole army; the actual order is always
    -- preceded by a forced live re-read (forceLive), so the memo can never
    -- stamp an order onto an engineer that just became busy.
    if Memo ~= false and not forceLive then
        local cached = Memo.FreeState[unit]
        if cached ~= nil then
            if cached.Ok then
                return true
            end
            return false, cached.Reason
        end
    end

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

        -- v46: walking to the spot this mod parked it at is not work. Only a
        -- move of our own counts; a player order or anything else keeps the
        -- engineer out of the pool exactly as before.
        local walkingToPark = Moves.OnlyOwn(unit)

        if not walkingToPark then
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
        if Memo ~= false then
            Memo.FreeState[unit] = { Ok = false, Reason = "unit safety check failed" }
        end
        return false, "unit safety check failed: " .. tostring(allowed)
    end
    if not allowed then
        if Memo ~= false then
            Memo.FreeState[unit] = { Ok = false, Reason = result }
        end
        return false, result
    end

    if Memo ~= false then
        Memo.FreeState[unit] = { Ok = true }
    end

    return true
end

local function CheckDomainMoveCandidate(unit, owner, domain, target, pathVerified)
    local freeOk, freeReason = CheckFreeUnitState(unit, owner, true)
    if not freeOk then
        return false, freeReason
    end

    local ok, allowed, result = pcall(function()
        -- The auto-recruit loop already probed the navmesh for exactly this
        -- target; never pay for the same query twice.
        if not pathVerified and not unit:CanPathTo(target) then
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
        if DistanceSquared2D(currentPosition, target) < K.MoveTargetArriveDistanceSquared then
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

local function TryIssueDomainMove(domain, unit, target, pathVerified)
    if Moves.Has(unit) then
        return false, "a previous domain move is still tracked"
    end

    local eligible, reason = CheckDomainMoveCandidate(
        unit,
        domain.Owner,
        domain,
        target,
        pathVerified
    )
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

    local queue = Moves.ReadQueue(unit)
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
        Moves.ByUnit[unit] = {
            Owner = domain.Owner,
            DomainId = domain.Id,
            Token = issuedMove._c_object,
            Position = { issuedMove.x, target[2], issuedMove.z },
        }
        MemoForgetFreeState(unit)
        Trace.Note("move", unit, Moves.ByUnit[unit].Position, domain.Id)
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

-- Unit positions are read at most once per engine slice: a single job
-- otherwise re-reads the position of every engineer in the army.
local function ReadUnitPosition(unit)
    if Memo ~= false then
        local cached = Memo.Position[unit]
        if cached ~= nil then
            return cached or false
        end
    end

    local ok, pos = pcall(Cascade.Read.Position, unit)
    if ok and type(pos) == "table"
        and IsFiniteNumber(pos[1]) and IsFiniteNumber(pos[3])
    then
        local record = { pos[1], pos[2], pos[3] }
        if Memo ~= false then
            Memo.Position[unit] = record
        end
        return record
    end

    if Memo ~= false then
        Memo.Position[unit] = false
    end

    return false
end

-- Navmesh queries are the single most expensive call the mod can make, so they
-- are asked lazily (only for candidates that may actually receive the order)
-- and never for a whole army at once.
local function CanUnitPathTo(unit, position)
    -- The branch below dereferences the unit, so a missing candidate has to be
    -- rejected before it can raise inside the scan (v19).
    if not unit then
        return false
    end

    if not IsEngineFunction(unit.CanPathTo) then
        return true
    end

    local ok, canPath = pcall(function()
        return unit:CanPathTo(position)
    end)
    if not ok then
        return false
    end

    return canPath ~= false
end

local function CollectAutoRecruitUnits(owner)
    -- One brain enumeration per owner per pass: a pass may ask for the same
    -- army's engineers from dozens of domains and from every job candidate.
    if Memo ~= false then
        local cached = Memo.EngineersByOwner[owner]
        if cached ~= nil then
            return cached
        end
    end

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

    if Memo ~= false then
        Memo.EngineersByOwner[owner] = units
    end

    return units
end

local DefaultFactionByIndex = {
    [1] = "UEF",
    [2] = "AEON",
    [3] = "CYBRAN",
    [4] = "SERAPHIM",
    [5] = "NOMADS",
}

local KnownFactionKeys = {
    "UEF",
    "AEON",
    "CYBRAN",
    "SERAPHIM",
    "NOMADS",
}

local function GetArmyFactionCategory(owner)
    local brains = ArmyBrains
    if type(brains) ~= "table" then
        return false
    end

    local brain = brains[owner]
    if type(brain) ~= "table" then
        return false
    end

    if type(brain.FactionCategory) == "string" and string.len(brain.FactionCategory) > 0 then
        return string.upper(brain.FactionCategory)
    end
    if type(brain.FactionName) == "string" and string.len(brain.FactionName) > 0 then
        return string.upper(brain.FactionName)
    end

    if IsEngineFunction(brain.GetFactionIndex) then
        local ok, idx = pcall(function()
            return brain:GetFactionIndex()
        end)
        if ok and IsFiniteNumber(idx) then
            local modOk, factionsModule = pcall(import, "/lua/factions.lua")
            if modOk and type(factionsModule) == "table"
                and type(factionsModule.Factions) == "table"
                and type(factionsModule.Factions[idx]) == "table"
                and type(factionsModule.Factions[idx].Category) == "string"
                and string.len(factionsModule.Factions[idx].Category) > 0
            then
                return string.upper(factionsModule.Factions[idx].Category)
            end

            if DefaultFactionByIndex[idx] then
                return DefaultFactionByIndex[idx]
            end
        end
    end

    return false
end

local function GetUnitFactionCategory(unit)
    if Memo ~= false then
        local cached = Memo.Faction[unit]
        if cached ~= nil then
            return cached
        end
    end

    local bp = GetUnitBlueprintTable(unit)
    if bp then
        if type(bp.FactionCategory) == "string" and string.len(bp.FactionCategory) > 0 then
            if Memo ~= false then
                Memo.Faction[unit] = string.upper(bp.FactionCategory)
            end
            return string.upper(bp.FactionCategory)
        end
        if type(bp.General) == "table"
            and type(bp.General.FactionName) == "string"
            and string.len(bp.General.FactionName) > 0
        then
            if Memo ~= false then
                Memo.Faction[unit] = string.upper(bp.General.FactionName)
            end
            return string.upper(bp.General.FactionName)
        end
        if type(bp.CategoriesHash) == "table" then
            for index = 1, table.getn(KnownFactionKeys) do
                local key = KnownFactionKeys[index]
                if bp.CategoriesHash[key] then
                    if Memo ~= false then
                        Memo.Faction[unit] = key
                    end
                    return key
                end
            end
        end
    end

    local ok, directFaction = pcall(function()
        return unit.FactionCategory
    end)
    if ok and type(directFaction) == "string" and string.len(directFaction) > 0 then
        if Memo ~= false then
            Memo.Faction[unit] = string.upper(directFaction)
        end
        return string.upper(directFaction)
    end

    if Memo ~= false then
        Memo.Faction[unit] = false
    end

    return false
end

local function ParseTechTier(unit)
    -- FAF Blueprints.lua sets bp.TechCategory to a string ('TECH1'..'TECH3',
    -- 'EXPERIMENTAL'), while lightweight unit tests may pass numbers (1..3).
    if Memo ~= false then
        local cached = Memo.TechTier[unit]
        if cached ~= nil then
            return cached
        end
    end

    local ok, tier = pcall(function()
        local cats = categories or {}
        if UnitHasCategoryFlag(unit, cats.EXPERIMENTAL, "EXPERIMENTAL") then
            return 4
        end
        if UnitHasCategoryFlag(unit, cats.TECH3, "TECH3") then
            return 3
        end
        if UnitHasCategoryFlag(unit, cats.TECH2, "TECH2") then
            return 2
        end
        if UnitHasCategoryFlag(unit, cats.TECH1, "TECH1") then
            return 1
        end

        local bp = GetUnitBlueprintTable(unit)
        if bp then
            if IsFiniteNumber(bp.TechCategory) then
                return bp.TechCategory
            end
            if type(bp.TechCategory) == "string" then
                local tech = string.upper(bp.TechCategory)
                if tech == "EXPERIMENTAL" then return 4 end
                if tech == "TECH3" then return 3 end
                if tech == "TECH2" then return 2 end
                if tech == "TECH1" then return 1 end
            end
        end

        return 0
    end)

    if ok and type(tier) == "number" then
        if Memo ~= false then
            Memo.TechTier[unit] = tier
        end
        return tier
    end

    if Memo ~= false then
        Memo.TechTier[unit] = 0
    end

    return 0
end

local function PointInsideDomainBounds(domain, pos)
    local bounds = domain.Bounds
    if type(bounds) ~= "table" then
        return false
    end

    return pos[1] >= bounds.MinX and pos[1] <= bounds.MaxX
        and pos[3] >= bounds.MinZ and pos[3] <= bounds.MaxZ
end

local function CollectDomainStructureBlueprints(domain)
    local bpSet = {}
    local uniqueList = {}

    local function addBp(bpId)
        if type(bpId) == "string" and string.len(bpId) > 0 and not bpSet[bpId] then
            bpSet[bpId] = true
            table.insert(uniqueList, bpId)
        end
    end

    for _, rec in pairs(domain.Structures or {}) do
        if type(rec) == "table" then
            addBp(rec.Bp)
        end
    end
    for _, job in pairs(domain.Jobs or {}) do
        if type(job) == "table" then
            addBp(job.BlueprintId)
        end
    end
    for _, pending in pairs(domain.PendingRebuilds or {}) do
        if type(pending) == "table" then
            addBp(pending.BlueprintId)
        end
    end

    -- Create() triggers AutoRecruitTick() before the first JobsTick() fills
    -- domain.Structures; inspect live owned structures inside Bounds so newly
    -- drawn domains immediately select engineers able to rebuild their base.
    if table.getn(uniqueList) == 0 and type(CollectOwnerStructures) == "function" then
        local liveStructures = CollectOwnerStructures(domain.Owner)
        if liveStructures then
            local total = table.getn(liveStructures)
            for index = 1, total do
                local entry = liveStructures[index]
                if PointInsideDomainBounds(domain, entry.Pos) then
                    local bp = GetUnitBlueprintTable(entry.Unit)
                    if bp and type(bp.BlueprintId) == "string" then
                        addBp(bp.BlueprintId)
                    end
                end
            end
        end
    end

    return uniqueList
end

local function ScoreRecruitCandidate(unit, armyFaction, domainBlueprints)
    local unitFaction = GetUnitFactionCategory(unit)
    local ownFaction = 1
    if armyFaction and unitFaction and unitFaction ~= "UNKNOWN" then
        ownFaction = (unitFaction == armyFaction) and 1 or 0
    end

    local rebuildCount = 0
    local bpTotal = table.getn(domainBlueprints)
    if bpTotal > 0 and type(ResolveBuildableBlueprint) == "function" then
        for index = 1, bpTotal do
            local resolved = ResolveBuildableBlueprint(unit, domainBlueprints[index])
            if resolved then
                rebuildCount = rebuildCount + 1
            end
        end
    end
    local canRebuildAny = (rebuildCount > 0) and 1 or 0
    local techTier = ParseTechTier(unit)

    return {
        CanRebuildAny = canRebuildAny,
        OwnFaction = ownFaction,
        FitClass = canRebuildAny * 2 + ownFaction, -- 3=own+rebuild, 2=rebuild, 1=own, 0=other
        RebuildCount = rebuildCount,
        TechTier = techTier,
    }
end

--- v36/v37: who hires which engineer. The arbitration needs the recruiting
--- domains of an army, their centres, their open work and the walk each of them
--- asks for - all of it lives on one table so the chunk stays inside FA's 200
--- local variables (FA compiles mods with Lua 5.0, where locals are few).
---
--- v36 answer to "the oldest domain takes every free engineer": an engineer goes
--- to the nearest domain that still has a room. v37 answer to "the domain is
--- near, but its broken building is far": the walk is measured to the work, not
--- to the centre - a zone whose damage sits next door wins even if its centre is
--- farther away.
--- v38: where idle engineers stand. The table is declared here because
--- AutoRecruitForDomain needs the parking target, while the helpers are defined
--- next to the job engine (they read JobByUnit and the structure snapshot).
local Park = {
    RadiusSq = 400,        -- 20 m: inside the dome (or near the centre) already counts
                           -- as parked, so nobody is nudged a few metres and then
                           -- misses a job that appears while it walks
    ClumpSq = 25,          -- 5 m: two engineers closer than this are shoulder to
                           -- shoulder and one of them may step to its own slot
    RingRadius = 12,       -- fallback ring when the dome size is unknown (12 m)
    RingStep = 7,          -- rings step this far apart, so slots never collide
    MinSpotRadius = 5,     -- innermost allowed ring: never inside the generator
    RingSlots = 6,         -- slots per ring: 12 m apart on the first ring
    CentreRadius = 10,     -- the domain centre is a ring as well, not a single dot
    CentreStep = 7,
    CentreSlots = 6,
    MaxRing = 3,           -- rings per site before slots start sharing (rare)
    IdlePassesBeforePark = 2,  -- two job-free passes (~10 s) before anyone is parked:
                               -- walking costs availability, so parking waits
    RechargeRatio = 0.9,   -- domes below 90% get idle engineers
    FullRatio = 0.99,      -- a dome at 99% is done
}

local RecruitWork = {}

local function RecruitWorkPoint(position, x, z)
    local dx = position[1] - x
    local dz = position[3] - z
    return dx * dx + dz * dz
end

--- Hot domains of one army with their centres, cached for the pass.
function RecruitWork.Centers(owner)
    local cache = Memo ~= false and Memo.RecruitCenters or false
    if cache then
        local cached = cache[owner]
        if cached ~= nil then
            return cached
        end
    end

    local list = {}
    for _, domain in pairs(Domains) do
        if domain.Owner == owner and IsAutoRecruitAllowed(domain) then
            local center = GetDomainCenter(domain)
            if center then
                table.insert(list, { Domain = domain, X = center[1], Z = center[3] })
            end
        end
    end

    if cache then
        cache[owner] = list
    end

    return list
end

--- How many workers a job may still take (mirrors GetMaxWorkersForJob, which
--- lives further down the file next to the job engine).
local function RecruitWorkRoom(job)
    if job.Kind == "repair" then
        return K.MaxWorkersPerRepairJob
    end
    if job.Kind == "rebuild" and job.Target == false then
        return 1
    end

    return K.MaxWorkersPerRebuildJob
end

--- v37: the tasks of one domain ordered by their walk from its centre, cached
--- for the pass. Only the first RecruitWorkJobCap entries can ever be the nearest
--- open one, so the per-engineer comparison never walks the whole job list.
function RecruitWork.Open(domain)
    local JobCap = 12
    local cache = Memo ~= false and Memo.OpenWork or false
    if cache then
        local cached = cache[domain.Id]
        if cached ~= nil then
            return cached
        end
    end

    local list = {}
    local jobs = domain.Jobs
    local center = GetDomainCenter(domain)
    if type(jobs) == "table" and center then
        for key, job in pairs(jobs) do
            if type(job) == "table" and type(job.Pos) == "table" then
                table.insert(list, {
                    Job = job,
                    Key = tostring(key),
                    LegSq = RecruitWorkPoint(job.Pos, center[1], center[3]),
                })
            end
        end
        -- [DESYNC-FIX Z2] Почему: при равных LegSq порядок задавал обход хеша, а
        -- усечение до JobCap отбрасывало разные задачи у разных клиентов. Полный
        -- порядок по ТЗ: LegSq, Pos[1], Pos[3], затем ключ задачи (уникальная строка
        -- domain.Jobs). Усечение строго после сортировки. См. REPORT.md §4.7.
        if table.getn(list) > 1 then
            table.sort(list, function(a, b)
                if a.LegSq ~= b.LegSq then
                    return a.LegSq < b.LegSq
                end
                local pa, pb = a.Job.Pos, b.Job.Pos
                if pa[1] ~= pb[1] then
                    return pa[1] < pb[1]
                end
                if pa[3] ~= pb[3] then
                    return pa[3] < pb[3]
                end
                return a.Key < b.Key
            end)
        end
        while table.getn(list) > JobCap do
            table.remove(list)
        end
    end

    if cache then
        cache[domain.Id] = list
    end

    return list
end

--- A rebuild job counts only for an engineer that can build that blueprint;
--- repairs and assists are open to any engineer (the engine validates the
--- target when the order is issued).
local function RecruitWorkOpenFor(job, unit)
    if (job.WorkerCount or 0) >= RecruitWorkRoom(job) then
        return false
    end

    if job.Kind == "rebuild" and job.BlueprintId then
        if type(ResolveBuildableBlueprint) ~= "function" then
            return true
        end
        return ResolveBuildableBlueprint(unit, job.BlueprintId) ~= nil
    end

    return true
end

--- The walk this domain really asks of an engineer: its centre (where the hire
--- order sends it) plus the leg from the centre to the nearest task the engineer
--- can take. Real work waiting is worth about 30 m of extra walking, so a zone
--- with a broken building wins a modest detour but never a long one: a fresh
--- zone drawn next to idle engineers still gets staffed (v36 behaviour).
local function RecruitWorkWalk(domain, unit, position, centerX, centerZ)
    local WorkPatience = 30
    -- One pair (domain, engineer) is compared by every domain that wants that
    -- engineer, so the walk is worked out once per pass.
    local cache = Memo ~= false and Memo.WorkScore or false
    local perUnit = cache and cache[unit] or false
    if perUnit then
        local cached = perUnit[domain.Id]
        if cached ~= nil then
            return cached
        end
    end

    local centerDist = RecruitWorkPoint(position, centerX, centerZ)
    local legs = RecruitWork.Open(domain)
    local bestLeg = false
    for index = 1, table.getn(legs) do
        local entry = legs[index]
        if RecruitWorkOpenFor(entry.Job, unit) then
            bestLeg = entry.LegSq   -- the list is sorted: this is the nearest one
            break
        end
    end

    -- Legs are summed, not their squares: sqrt(a) + sqrt(b) keeps the ordering
    -- of two walks honest.
    local score = math.sqrt(centerDist)
    if bestLeg then
        score = score + math.sqrt(bestLeg) - WorkPatience
    end

    if cache then
        if not perUnit then
            perUnit = {}
            cache[unit] = perUnit
        end
        perUnit[domain.Id] = score
    end

    return score
end

--- True when another domain of the same army is a better place for this engineer:
--- it gets it to real work sooner, or - with no work anywhere - its centre is
--- closer. A free slot is required; an exact tie goes to the older domain.
function RecruitWork.Better(domain, unit, position, center)
    local myScore = RecruitWorkWalk(domain, unit, position, center[1], center[3])
    local list = RecruitWork.Centers(domain.Owner)
    for index = 1, table.getn(list) do
        local entry = list[index]
        local other = entry.Domain
        if other.Id ~= domain.Id and CountMembers(other) < K.AutoRecruitTarget then
            local otherScore = RecruitWorkWalk(other, unit, position, entry.X, entry.Z)
            local better = otherScore < myScore - 0.25
                or (otherScore <= myScore + 0.25 and other.Id < domain.Id)
            if better then
                return true
            end
        end
    end

    return false
end

local function CheckAutoRecruitCandidate(unit, owner, domain, target)
    local freeOk, freeReason = CheckFreeUnitState(unit, owner)
    if not freeOk then
        return false, freeReason
    end

    -- Returns true, insideFlag, distanceSqToCenter on success. The navmesh
    -- query is deliberately NOT made here: it is deferred to the moment this
    -- engineer is actually recruited (see AutoRecruitForDomain), so a domain
    -- only pays for the engineers it really hires.
    local currentPosition = ReadUnitPosition(unit)
    if not currentPosition then
        return false, "unit position is unavailable"
    end

    local distSq = DistanceSquared2D(currentPosition, target)
    if IsPointInsidePolygon(currentPosition, domain.Polygon) then
        return true, true, distSq, currentPosition
    end

    return true, false, distSq, currentPosition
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
    if count >= K.AutoRecruitTarget then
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

    local armyFaction = GetArmyFactionCategory(domain.Owner)
    local domainBlueprints = CollectDomainStructureBlueprints(domain)

    local eligible = {}
    for _, unit in pairs(units) do
        if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            and IsPureFieldEngineer(unit)
            and EngineerDomainByUnit[unit] == nil
            and domain.Members[unit] == nil
            and domain.AutoExcluded[unit] == nil
        then
            local ok, inside, distSq, position = CheckAutoRecruitCandidate(unit, domain.Owner, domain, target)
            if ok then
                local score = ScoreRecruitCandidate(unit, armyFaction, domainBlueprints)
                table.insert(eligible, {
                    Unit = unit,
                    Position = position,
                    Inside = inside == true,
                    DistSq = distSq or 0,
                    FitClass = score.FitClass,
                    RebuildCount = score.RebuildCount,
                    TechTier = score.TechTier,
                })
            end
        end
    end

    if table.getn(eligible) == 0 then
        return 0
    end

    table.sort(eligible, function(a, b)
        if a.FitClass ~= b.FitClass then
            return a.FitClass > b.FitClass
        end
        if a.RebuildCount ~= b.RebuildCount then
            return a.RebuildCount > b.RebuildCount
        end
        if a.TechTier ~= b.TechTier then
            return a.TechTier > b.TechTier
        end
        if a.Inside ~= b.Inside then
            return a.Inside == true
        end
        if a.DistSq ~= b.DistSq then
            return a.DistSq < b.DistSq
        end

        -- [DESYNC-FIX Z1] Почему: tostring(unit) — процессо-зависимое значение (REPORT.md §4.2);
        -- tie-break по нему может дать разный порядок у клиентов. EntityId уникален
        -- у живой сущности; nil ставим после заданных с обеих сторон; равные id —
        -- один и тот же объект, взаимозаменяемы. См. REPORT.md §4.2.
        return CompareEntityOrder(a.Unit.EntityId, a.Position, b.Unit.EntityId, b.Position) < 0
    end)

    local recruited = 0
    local moved = 0
    local alreadyInside = 0
    local pathProbes = 0
    for index = 1, table.getn(eligible) do
        if CountMembers(domain) >= K.AutoRecruitTarget then
            break
        end

        local entry = eligible[index]
        local unit = entry.Unit
        if EngineerDomainByUnit[unit] == nil and domain.Members[unit] == nil then
            -- v36/v37: do not pull an engineer across the map when another zone
            -- gets it to real work sooner - unless it already stands inside this one.
            local deferToNeighbour = entry.Inside ~= true
                and entry.Position ~= nil
                and RecruitWork.Better(domain, unit, entry.Position, target)

            -- Engineers already standing inside the domain need no navmesh
            -- query at all; moving one in needs a single bounded probe.
            local pathOk = deferToNeighbour ~= true
            if pathOk and not entry.Inside then
                if pathProbes >= K.MaxPathProbesPerRecruit then
                    pathOk = false
                else
                    pathProbes = pathProbes + 1
                    pathOk = CanUnitPathTo(unit, target)
                end
            end

            if pathOk then
                domain.Members[unit] = true
                EngineerDomainByUnit[unit] = domain.Id
                recruited = recruited + 1

                -- v38: walk to the parking spot (under a shield generator when
                -- the domain has one) instead of the bare centre.
                local moveTarget = target
                local parkSpot = Park.SpotFor and Park.SpotFor(domain, unit) or false
                if parkSpot then
                    moveTarget = parkSpot
                end

                -- The navmesh was already probed for `target`; reuse that probe
                -- only when the parking spot is the same point (no shield in the
                -- domain), otherwise the new destination needs its own probe.
                local sameTarget = DistanceSquared2D(moveTarget, target) < 0.0625
                if entry.Inside then
                    alreadyInside = alreadyInside + 1
                elseif TryIssueDomainMove(domain, unit, moveTarget, (not entry.Inside) and sameTarget) then
                    moved = moved + 1
                end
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
            K.AutoRecruitTarget
        ))
    end

    return recruited
end

function AutoRecruitTick()
    -- Own memo when called standalone (Create / manual staffing); nested calls
    -- share the pass memo that the caller already opened.
    local opened = MemoOpen()
    local recruited = 0
    for _, domain in pairs(Domains) do
        recruited = recruited + AutoRecruitForDomain(domain)
    end
    MemoClose(opened)

    return recruited
end

function RosterTick()
    -- Full synchronous pass (tests and one-shot callers). The in-game cadence
    -- calls RosterTickSlice instead so the same work is spread over 50 ticks.
    local opened = MemoOpen()
    PruneStaleMembers()
    Moves.Prune()
    AutoRecruitTick()
    -- Job work piggybacks on the roster cadence: no per-tick engine traffic.
    local jobsOk, jobsTick = pcall(function()
        return JobsTick
    end)
    if jobsOk and type(jobsTick) == "function" then
        jobsTick()
    end
    MemoClose(opened)
end

--- Manual staff entry point for the Sim callback: the engine attaches the
--- current selection, so a panel button can pin engineers to the domain under
--- the cursor without a second click mode.
---@param data table { Position = Vector2 }
---@param selection Unit[]
---@param secureUnits function
function AssignSelectionToDomain(data, selection, secureUnits)
    AssignSelected(data, selection, secureUnits)
end

function AssignSelected(data, selection, secureUnits)
    local owner = GetRequestingArmy(data)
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
        -- v34: the click point is what makes a missed Staff click diagnosable
        -- (11 of them in game_28259025 were just empty ground).
        LOG(string.format(
            "Supreme Commander Domain E2: no owned domain at staffing click for army %d at (%.1f, %.1f)",
            owner,
            position[1],
            position[3]
        ))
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
                        Moves.Cancel(domain.Id, unit)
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
                        Moves.Cancel(previousId, unit)
                    end

                    local leaveOk, leave = pcall(function()
                        return LeaveJobsElsewhere
                    end)
                    if leaveOk and type(leave) == "function" then
                        leave(unit, domain)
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
    local owner = GetRequestingArmy(data)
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
        Moves.Cancel(domain.Id, unit)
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

    -- unit:CanBuild is a C++ blueprint-table lookup; scores and capability
    -- gates ask the same question for every domain, so answer it once.
    local bucket = false
    if Memo ~= false then
        bucket = Memo.CanBuild[unit]
        if bucket == nil then
            bucket = {}
            Memo.CanBuild[unit] = bucket
        elseif bucket[blueprintId] ~= nil then
            if bucket[blueprintId] then
                return true
            end
            return false, "engineer cannot build the requested blueprint"
        end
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
        if bucket ~= false then
            bucket[blueprintId] = false
        end
        return false, reason
    end

    if bucket ~= false then
        bucket[blueprintId] = true
    end

    return true
end

local function LookupBlueprintTable(blueprintId)
    if type(blueprintId) ~= "string" or string.len(blueprintId) == 0 then
        return false
    end

    local ok, bp = pcall(Cascade.Read.BlueprintById, blueprintId)
    if ok and type(bp) == "table" then
        return bp
    end

    return false
end

-- Resolves blueprintId (or its General.UpgradesFrom / UpgradesFromBase chain
-- when an upgraded structure such as urb4207 lacks BUILTBYTIER*ENGINEER) to
-- the highest-tier blueprint this engineer can directly build.
-- Returns: resolvedBpId, downgradeHops (0 = exact match) on success;
--          false, reason on failure.
ResolveBuildableBlueprint = function(unit, blueprintId)
    if type(blueprintId) ~= "string" or string.len(blueprintId) == 0 then
        return false, "blueprint id must be a non-empty string"
    end

    -- Result (blueprint id + upgrade hops) is a pure function of the immutable
    -- blueprint tables, so it is memoised for the whole pass: recruiting scores
    -- otherwise re-walk the upgrade chain for every domain and candidate.
    local bucket = false
    if Memo ~= false then
        bucket = Memo.Resolve[unit]
        if bucket == nil then
            bucket = {}
            Memo.Resolve[unit] = bucket
        end
        local cached = bucket[blueprintId]
        if cached ~= nil then
            if cached.Resolved then
                return cached.Resolved, cached.Hops
            end
            return false, cached.Reason
        end
    end

    -- A blueprint with a parent in its upgrade chain is NOT automatically
    -- upgrade-only: support factories, T2/T3 mexes, shields and radars are also
    -- placed from scratch by engineers. The blueprint says so itself with a
    -- BUILTBY...ENGINEER / COMMANDER category. Without one (HQ factories,
    -- upgrade-only shields) it is obtained in place, even if some mod exposes it
    -- in a build menu: ordering it from scratch gave an impossible "T2 HQ".
    local upgradeOnly = not Cascade.Placeable(blueprintId)

    local directOk, reason = false, "blueprint only exists as an in-place upgrade; rebuilding its base instead"
    if not upgradeOnly then
        directOk, reason = CanEngineerBuildBlueprint(unit, blueprintId)
    end
    if directOk then
        if bucket ~= false then
            bucket[blueprintId] = { Resolved = blueprintId, Hops = 0 }
        end
        return blueprintId, 0
    end

    local visited = {}
    visited[blueprintId] = true
    local currentId = blueprintId
    local fallbackBp, fallbackHops = false, 0
    for hops = 1, 8 do
        local parentId = Cascade.ParentBp(currentId)
        if not parentId or visited[parentId] then
            break
        end
        visited[parentId] = true
        if CanEngineerBuildBlueprint(unit, parentId) then
            -- A blueprint that exists on its own is what an empty cell takes:
            -- asking the engine for an upgrade-only blueprint ("a T2 HQ from
            -- scratch") is refused, and that is the impossible building the
            -- player reported. The highest such blueprint wins, so a T2 engineer
            -- rebuilds a T3 HQ as a T1 HQ, not as a T2 that cannot be placed.
            if Cascade.Placeable(parentId) then
                if bucket ~= false then
                    bucket[blueprintId] = { Resolved = parentId, Hops = hops }
                end
                return parentId, hops
            end
            -- Nothing placeable is reachable: keep the old downgrade answer so a
            -- chain whose base is not in this engineer's menu still gets rebuilt
            -- as far up the chain as it can.
            if not fallbackBp then
                fallbackBp, fallbackHops = parentId, hops
            end
        end
        currentId = parentId
    end

    if fallbackBp then
        if bucket ~= false then
            bucket[blueprintId] = { Resolved = fallbackBp, Hops = fallbackHops }
        end
        return fallbackBp, fallbackHops
    end

    if bucket ~= false then
        bucket[blueprintId] = { Resolved = false, Reason = reason }
    end

    return false, reason
end

local function BlueprintUpgradesFrom(childBpId, parentBpId)
    if type(childBpId) ~= "string" or type(parentBpId) ~= "string" then
        return false
    end
    if childBpId == parentBpId then
        return false
    end

    -- Blueprint chains are immutable: cache the answer per pass so a wall row
    -- with one rebuild job never re-walks the same upgrade chain per segment.
    local bucket = false
    if Memo ~= false then
        bucket = Memo.UpgradesFrom[childBpId]
        if bucket == nil then
            bucket = {}
            Memo.UpgradesFrom[childBpId] = bucket
        elseif bucket[parentBpId] ~= nil then
            return bucket[parentBpId]
        end
    end

    local visited = {}
    visited[childBpId] = true
    local currentId = childBpId
    for _ = 1, 8 do
        local bp = LookupBlueprintTable(currentId)
        local general = bp and bp.General
        local upFrom = general and (general.UpgradesFrom or general.UpgradesFromBase)
        if type(upFrom) ~= "string" or string.len(upFrom) == 0
            or upFrom == "none" or visited[upFrom]
        then
            return false
        end
        if upFrom == parentBpId or string.lower(upFrom) == string.lower(parentBpId) then
            if bucket ~= false then
                bucket[parentBpId] = true
            end
            return true
        end
        visited[upFrom] = true
        currentId = upFrom
    end

    if bucket ~= false then
        bucket[parentBpId] = false
    end

    return false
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
    ParkingPickups = 0,        -- v46: engineers taken while walking to their spot
    TierWaiting = 0,           -- v47: rebuilds waiting for a higher-tier engineer
    CascadeBuilds = 0,         -- v47: rebuilds started one tier lower
    CascadeUpgrades = 0,       -- v47: upgrade orders issued on a cascade build
    CascadeRestarts = 0,       -- v47: interim buildings lost and rebuilt
    CascadeUpgradeWaits = 0,   -- v47: upgrades held back while a factory produces
    CascadeNoStep = 0,         -- v47: requests with no in-place upgrade chain
    TierPreemptions = 0,       -- v47: walking orders handed to a better engineer

    RejectQueue = 0,
    RejectAi = 0,
    RejectProtected = 0,
    RejectCapability = 0,
    RejectNoPath = 0,
    RejectOther = 0,
    ExternalRepair = 0,
    AbandonedAdopted = 0,
    DroughtCapRaises = 0,
    OwnerDemolitions = 0,      -- E5: rebuilds suppressed by owner intent
    OwnerDemolitionsSelfDestruct = 0,   -- E5 breakdown: Ctrl+K / self-destruct
    OwnerDemolitionsReclaim = 0,        -- E5 breakdown: own army reclaimed it
    FactoryQueuesCaptured = 0, -- E6: factory queues snapshotted
    FactoryQueuesRestored = 0, -- E6: queues reissued after a rebuild
    FactoryOrdersRestored = 0, -- E6: production orders reissued in total
    Errors = 0,          -- v19: contained scan failures (see ReportScanError)
    ErrorLogs = 0,
    UnfinishedVanished = 0,
}

-- v19: one bad domain must never take the whole scan down again. In
-- game_28256065 a single "table index is nil" inside AssignJobWorker escaped
-- RosterTickSlice, killed MonitorRoster at 00:14 and no structure in domains 2
-- and 4-12 was ever rebuilt again. Every unit of scan work now runs under pcall
-- and failures are counted and logged at a bounded rate.
K.ErrorLogLimit = 5
ReportScanError = function(context, err)
    JobsMetrics.Errors = JobsMetrics.Errors + 1
    if RosterWatch.IsOom(err) then
        -- Under OOM every fresh string is another failing allocation: log one
        -- already-interned static line (guarded, in case WARN itself fails),
        -- then release the monitor thread and the pass memo so the GC can
        -- reclaim them instead of hammering the exhausted heap every 5 s.
        if JobsMetrics.ErrorLogs < K.ErrorLogLimit then
            JobsMetrics.ErrorLogs = JobsMetrics.ErrorLogs + 1
            pcall(WARN, "Supreme Commander Domain E4: out of memory - roster scan paused to free Lua heap")
        end
        RosterWatch.OomPaused = true
        local tickOk, tick = pcall(RosterWatch.ReadTick)
        if tickOk and tick then
            RosterWatch.OomPauseClock = "tick"
            RosterWatch.OomPauseUntil = tick + RosterWatch.OomCooldownTicks
        else
            local timeOk, seconds = pcall(Cascade.Read.GameTimeSeconds)
            if timeOk and type(seconds) == "number" then
                RosterWatch.OomPauseClock = "seconds"
                RosterWatch.OomPauseUntil = seconds + RosterWatch.OomCooldownSeconds
            else
                -- No clock: keep the scan paused rather than allocating into
                -- an exhausted heap every 5 s.
                RosterWatch.OomPauseClock = false
                RosterWatch.OomPauseUntil = false
            end
        end
        RosterMonitorActive = false
        RosterCycle = false
        Memo = false
        MemoDepth = 0
        return
    end
    if JobsMetrics.ErrorLogs < K.ErrorLogLimit then
        JobsMetrics.ErrorLogs = JobsMetrics.ErrorLogs + 1
        -- [DESYNC-FIX Z4] Почему: строка без tick= не сопоставляется между клиентами.
        -- Срез не повторяется (частичные эффекты уже случились); лимит логов
        -- ErrorLogLimit сохранён. См. REPORT.md §4.4.
        local tickOk, tick = pcall(RosterWatch.ReadTick)
        -- R7: адреса объектов в тексте ошибки заменяются, чтобы строки совпадали
        -- между клиентами. REPORT.md §4.8.
        local text = string.gsub(tostring(err), "0x%x+", "0xADDR")
        WARN(string.format(
            "Supreme Commander Domain E4: %s failed (contained) tick=%s: %s",
            tostring(context),
            tostring(tickOk and tick or "unknown"),
            text
        ))
    end
end

local function GetStructureCategory()
    if not categories then
        return false
    end

    return categories.STRUCTURE or false
end

-- `margin` grows the rectangle outwards. Structure tracking passes
-- DomainEdgeMargin (a perimeter wall row sits on the border); player-facing
-- geometry (draw/delete clicks) keeps the exact test.
local function IsInsideBounds(domain, position, margin)
    local bounds = domain.Bounds
    if type(bounds) ~= "table" then
        return false
    end

    margin = margin or 0
    return position[1] >= bounds.MinX - margin and position[1] <= bounds.MaxX + margin
        and position[3] >= bounds.MinZ - margin and position[3] <= bounds.MaxZ + margin
end

-- Forged Alliance snaps structure centres to half-integers (0.5 m grid: odd
-- skirts such as 1x1 walls land on x.5, even skirts such as 2x2 turrets land
-- on x.0). Preserving 0.5 m resolution keeps integer coordinates formatted as
-- "%d" while preventing 1x1 walls at 749.5 from colliding with 750.0.
local function HalfGridCoordString(value)
    local twice = math.floor(value * 2 + 0.5)
    local half = math.floor(twice / 2)
    if half * 2 == twice then
        return string.format("%d", half)
    end
    return string.format("%d.5", half)
end

local function PositionKey(position)
    return HalfGridCoordString(position[1]) .. ":" .. HalfGridCoordString(position[3])
end

-- A building that once stood finished at a cell must be rebuilt there even if
-- the last snapshot caught it mid-construction when it was destroyed
-- (game_28256372: a wall rebuilt by the domain died inside one 5-second scan,
-- so its record still said BeingBuilt and the rebuild was never re-issued).
-- The domain drops its whole table when it is removed, and the cap keeps a
-- perimeter wall line bounded.
K.CompletedPositionCap = 512

-- One table instead of three locals: ScanStructuresForDomain is close to
-- Lua 5.0's 32-upvalue ceiling (see VAULT.md, v24), so cheap helpers are
-- grouped rather than closed over one by one.
local ScanMemory = {}

function ScanMemory.MarkCompleted(domain, pKey)
    if type(domain.CompletedPositions) ~= "table" then
        domain.CompletedPositions = {}
        domain.CompletedPositionsCount = 0
    end
    if domain.CompletedPositions[pKey] ~= nil then
        return
    end
    if (domain.CompletedPositionsCount or 0) >= K.CompletedPositionCap then
        return
    end
    domain.CompletedPositions[pKey] = true
    domain.CompletedPositionsCount = (domain.CompletedPositionsCount or 0) + 1
end

function ScanMemory.WasCompleted(domain, pKey)
    return type(domain.CompletedPositions) == "table"
        and domain.CompletedPositions[pKey] == true
end

-- ============================================================================
-- v38: where idle engineers stand. Standing on the building that was just
-- repaired keeps them in the line of fire and bunches the whole staff on one
-- spot, so a member without a job parks under a shield generator of its domain -
-- spread over all of them, on a ring half-way along the dome radius (v64) - or
-- in the domain centre when there is no shield.
-- The domes themselves are the free-time job: repairing a shield generator
-- recharges the shield (FAF shield assist). v64: that job is created even
-- while other work remains and only ever receives engineers that no real job
-- needs - the old "wait for total silence" gate could starve a damaged shield
-- for the whole game.
-- ============================================================================
--- A structure with an active shield: FAF's Unit.lua sets MyShield for every
--- unit whose blueprint carries a shield, and removes it when the shield dies.
function Park.IsShield(unit)
    if unit == nil then
        return false
    end

    local ok, shield = pcall(function()
        return unit.MyShield
    end)

    return ok and shield ~= nil and shield ~= false
end

--- Shield strength 0..1, or false when the engine cannot tell.
--- v64: the bubble entity itself is the truth - FAF's lua/shield.lua keeps the
--- shield health on MyShield and only mirrors it into the engine's
--- GetShieldRatio. Reading the entity first means a game build without that
--- engine getter can no longer report "cannot tell" forever, which left every
--- damaged dome unassisted (field report: engineers never helped a shield).
function Park.Ratio(unit)
    if unit == nil then
        return false
    end

    local ok, ratio = pcall(function()
        local shield = unit.MyShield
        if shield and shield ~= true then
            local readMax, maxHealth = pcall(function()
                return shield:GetMaxHealth()
            end)
            if readMax and IsFiniteNumber(maxHealth) and maxHealth > 0 then
                local readHp, health = pcall(function()
                    return shield:GetHealth()
                end)
                if readHp and IsFiniteNumber(health) then
                    return health / maxHealth
                end
            end
        end
        if IsEngineFunction(unit.GetShieldRatio) then
            return unit:GetShieldRatio()
        end
        return false
    end)
    if not ok or not IsFiniteNumber(ratio) or ratio < 0 then
        return false
    end

    return ratio
end

--- False when the player switched the shield off: repairing it would do nothing.
function Park.IsUp(unit)
    if unit == nil then
        return false
    end

    local ok, up = pcall(function()
        if not IsEngineFunction(unit.ShieldIsOn) then
            return true
        end
        return unit:ShieldIsOn()
    end)

    return ok and up == true
end

--- Where the outer parking ring of a shield sits: half-way along the dome
--- radius, so the staff stands under the shield instead of hugging the
--- generator or crowding the centre (v64 field report: "they stood far from
--- the shield's borders"). FAF's blueprint ShieldSize is the diameter -
--- lua/shield.lua computes `radius = 0.5 * Size` - so half the radius is a
--- quarter of ShieldSize. An unknown size keeps the historical 12 m ring.
local function ShieldRingBase(unit)
    local ok, size = pcall(function()
        if not IsEngineFunction(unit.GetBlueprint) then
            return false
        end
        local blueprint = unit:GetBlueprint()
        local shieldBp = blueprint and blueprint.Defense and blueprint.Defense.Shield
        return shieldBp and shieldBp.ShieldSize
    end)

    if ok and IsFiniteNumber(size) and size > 0 then
        local base = size * 0.25
        if base >= Park.MinSpotRadius + 1 then
            return base
        end
    end

    return Park.RingRadius
end

--- Shield generators of a domain (alive, not under construction), cached for the
--- pass. Order is deterministic so parking slots never shuffle by hash order.
function Park.Shields(domain)
    local cache = Memo ~= false and Memo.ParkShields or false
    if cache then
        local cached = cache[domain.Id]
        if cached ~= nil then
            return cached
        end
    end

    local list = {}
    local structures = domain.Structures
    if type(structures) == "table" then
        for unit, rec in pairs(structures) do
            if rec and not rec.BeingBuilt and IsEntity(unit) and not unit.Dead
                and Park.IsShield(unit)
            then
                table.insert(list, {
                    Unit = unit,
                    Pos = rec.Pos,
                    RingBase = ShieldRingBase(unit),
                })
            end
        end
        -- [DESYNC-FIX Z1] Почему: tostring(unit) — процессо-зависимое значение (REPORT.md §4.2).
        -- Полный порядок по EntityId, nil — после заданных. См. REPORT.md §4.2.
        table.sort(list, function(a, b)
            return CompareEntityOrder(a.Unit.EntityId, a.Pos, b.Unit.EntityId, b.Pos) < 0
        end)
    end

    if cache then
        cache[domain.Id] = list
    end

    return list
end

--- Members of a domain ordered by EntityId, cached for the pass. The rank drives
--- both the shield choice and the parking slot, so an engineer keeps its place
--- while the roster is unchanged.
function Park.Ranks(domain)
    local members = domain.Members
    local empty = { Order = {}, Count = 0, Raw = 0 }
    if type(members) ~= "table" then
        return empty
    end

    local raw = 0
    for _ in pairs(members) do
        raw = raw + 1
    end

    local cache = Memo ~= false and Memo.ParkRank or false
    if cache then
        local cached = cache[domain.Id]
        if cached ~= nil and cached.Raw == raw then
            return cached
        end
    end

    local order = {}
    for unit in pairs(members) do
        if IsEntity(unit) and not unit.Dead then
            table.insert(order, unit)
        end
    end
    -- [DESYNC-FIX Z1] Почему: tostring(unit) — процессо-зависимое значение (REPORT.md §4.2).
    -- Порядок по EntityId, nil — после заданных; см. REPORT.md §4.2.
    local items = {}
    for index = 1, table.getn(order) do
        local unit = order[index]
        table.insert(items, { Unit = unit, Position = ReadUnitPosition(unit) or false })
    end
    table.sort(items, function(a, b)
        return CompareEntityOrder(a.Unit.EntityId, a.Position, b.Unit.EntityId, b.Position) < 0
    end)
    for index = 1, table.getn(items) do
        order[index] = items[index].Unit
    end

    local ranks = { Order = order, Count = table.getn(order), Raw = raw }
    for index = 1, ranks.Count do
        ranks[order[index]] = index
    end

    if cache then
        cache[domain.Id] = ranks
    end

    return ranks
end

--- One parking slot on a ring around `center`. v64: the rings fill from the
--- outer boundary inwards - ring 0 sits at `base`, half-way along the dome
--- radius, and deeper rings step towards the generator, so the outer boundary
--- of the whole parking area never crosses into the far half of the dome.
--- Slots 0..RingSlots-1 take the first ring, the next slots open the next
--- ring in. `seed` turns the whole ring (a different shield, a different
--- centre) so neighbouring sites do not line up. A slot that would fall
--- outside the domain walks in towards the site and finally lands on it: a
--- fortress wall inside the zone is normal, a parking spot in the mud
--- outside it is not.
function Park.RingSpot(domain, center, slot, seed, base)
    if not center then
        return false
    end
    base = base or Park.RingRadius

    local slots = Park.RingSlots
    local ring = math.floor(slot / slots)
    if ring >= Park.MaxRing then
        ring = Park.MaxRing - 1        -- beyond this slots share the innermost ring
    end
    -- E-7/E-34: EntityId is a string, and math.mod keeps the sign of its
    -- dividend. tonumber() turns a numeric id into a number, anything else
    -- becomes 0, and the sign is dropped so the offset stays in 0..6.
    local seedNumber = tonumber(seed) or 0
    if seedNumber < 0 then
        seedNumber = -seedNumber
    end
    local angle = math.mod(slot, slots) * (2 * math.pi / slots)
        + math.mod(seedNumber, 7) * 0.7

    local floor = base - (Park.MaxRing - 1) * Park.RingStep
    if floor < Park.MinSpotRadius then
        floor = Park.MinSpotRadius
    end
    local span = base - floor
    local radius = base
    if span >= 1 then
        radius = base - span * (ring / (Park.MaxRing - 1))
    end
    local cosA = math.cos(angle)
    local sinA = math.sin(angle)

    local point = {
        center[1] + cosA * radius,
        center[2],
        center[3] + sinA * radius,
    }
    if IsPointInsidePolygon(point, domain.Polygon) then
        return point
    end

    point[1] = center[1] + cosA * (radius * 0.5)
    point[3] = center[3] + sinA * (radius * 0.5)
    if IsPointInsidePolygon(point, domain.Polygon) then
        return point
    end

    return { center[1], center[2], center[3] }
end

--- The safe spot of one member: a slot on the ring of a shield generator (the
--- roster is dealt round-robin over the shields, so 15 engineers spread over all
--- of them instead of stacking on one; the ring sits half-way along the dome
--- radius, v64) or a slot on the ring of the domain centre when there is no
--- shield. Nieces neither point is ever shared.
function Park.Spot(domain, unit)
    local center = GetDomainCenter(domain)
    if not center then
        return false
    end

    local ranks = Park.Ranks(domain)
    local rank = ranks[unit]
    if not rank then
        return { center[1], center[2], center[3] }
    end

    local shields = Park.Shields(domain)
    local count = table.getn(shields)
    if count == 0 then
        local slot = rank - 1
        local centreSlots = Park.CentreSlots
        local ring = math.floor(slot / centreSlots)
        if ring >= Park.MaxRing then
            ring = Park.MaxRing - 1
        end
        local angle = math.mod(slot, centreSlots) * (2 * math.pi / centreSlots)
        local radius = Park.CentreRadius + ring * Park.CentreStep
        local spot = {
            center[1] + math.cos(angle) * radius,
            center[2],
            center[3] + math.sin(angle) * radius,
        }
        if IsPointInsidePolygon(spot, domain.Polygon) then
            return spot
        end
        return { center[1], center[2], center[3] }
    end

    local which = math.mod(rank - 1, count) + 1
    local slot = math.floor((rank - 1) / count)
    local shield = shields[which]

    return Park.RingSpot(domain, shield.Pos, slot, shield.Unit.EntityId or 0, shield.RingBase)
end

function Park.SpotFor(domain, unit)
    if not CanWorkDomain(domain) then
        return false
    end

    return Park.Spot(domain, unit)
end

--- True when the domain still owns a real job (repair / rebuild / assist).
--- Shield recharges are free-time work, so they do not count as "busy".
function Park.HasRealJobs(domain)
    local jobs = domain.Jobs
    if type(jobs) ~= "table" then
        return false
    end

    for _, job in pairs(jobs) do
        if not job.ShieldRecharge then
            return true
        end
    end

    return false
end

--- True when real work still waits for a free engineer. Then nobody is sent to
--- a parking slot: a walk would only cost availability, and the job engine gets
--- the man right now.
function Park.NeedsWorkers(domain)
    -- Reads domain.Jobs directly: DomainJobs() is declared further down the file
    -- (next to the job engine) and is not in scope here.
    local jobs = domain.Jobs
    if type(jobs) ~= "table" then
        return false
    end

    for _, job in pairs(jobs) do
        if not job.ShieldRecharge and (job.WorkerCount or 0) < RecruitWorkRoom(job) then
            return true
        end
    end

    return false
end

--- Walk every idle member to its spot. Busy units are left alone: a released
--- engineer still carries a tracked move, and TryIssueDomainMove refuses that by
--- itself, so no extra order can ever overwrite a player command.
---
--- v39: a member that already stands inside the parking area is not sent
--- anywhere - unless a neighbour is shoulder to shoulder with it (closer than
--- ClumpSq) and its own slot is further away than that. Then it steps aside to
--- its slot, so ten engineers waiting in the centre of a zone without shields do
--- not end up in one pile on the same coordinate.
function Park.Tick(domain)
    if not CanWorkDomain(domain) then
        return 0
    end

    -- Parking only happens in real free time: a domain with a job in flight, or
    -- with work still waiting for an engineer, keeps everybody where they are.
    -- The two-pass delay also stops a freshly hired engineer from being sent for
    -- a walk one tick before a job appears - walking costs availability.
    if Park.HasRealJobs(domain) or Park.NeedsWorkers(domain) then
        domain.ParkIdlePasses = 0
        return 0
    end

    domain.ParkIdlePasses = (domain.ParkIdlePasses or 0) + 1
    if domain.ParkIdlePasses < Park.IdlePassesBeforePark then
        return 0
    end

    local ranks = Park.Ranks(domain)
    if ranks.Count == 0 then
        return 0
    end

    local positions = {}
    for index = 1, ranks.Count do
        positions[index] = ReadUnitPosition(ranks.Order[index])
    end

    local moved = 0
    for index = 1, ranks.Count do
        local unit = ranks.Order[index]
        if JobByUnit[unit] == nil then
            local pos = positions[index]
            local spot = Park.Spot(domain, unit)
            if spot and pos then
                local toSpot = DistanceSquared2D(pos, spot)
                local go = toSpot > Park.RadiusSq
                if not go and toSpot > Park.ClumpSq then
                    for other = 1, ranks.Count do
                        if other ~= index and positions[other] ~= false
                            and DistanceSquared2D(pos, positions[other]) < Park.ClumpSq
                        then
                            go = true
                            break
                        end
                    end
                end

                if go and TryIssueDomainMove(domain, unit, spot) then
                    moved = moved + 1
                end
            end
        end
    end

    if moved > 0 then
        JobsMetrics.ParkMoves = (JobsMetrics.ParkMoves or 0) + moved
    end

    return moved
end

-- Engine truth for Ctrl+K, independent of our hook: FAF's lua/selfdestruct.lua
-- sets `unit.SelfDestructThread` the moment the countdown starts and leaves it
-- set when the unit dies, so a vanished structure still carries the evidence.
function ScanMemory.IsSelfDestructing(unit)
    if unit == nil then
        return false
    end

    local ok, thread = pcall(function()
        return unit.SelfDestructThread
    end)
    return ok and thread ~= nil and thread ~= false
end

--- v52: a cell the owner demolished is forgotten completely - no "a finished
--- building once stood here" marker, no pending request, no open job. Without
--- this the cell kept counting as "to restore" long after the demolition was
--- suppressed, which is exactly what the report described: the building stayed in
--- the domain as "restore me" even when nothing was rebuilt.
function ScanMemory.ForgetCell(domain, pKey)
    if type(domain.CompletedPositions) ~= "table" then
        return 0
    end
    if domain.CompletedPositions[pKey] ~= true then
        return 0
    end

    domain.CompletedPositions[pKey] = nil
    domain.CompletedPositionsCount = math.max(0, (domain.CompletedPositionsCount or 1) - 1)
    return 1
end

--- v52 diagnostic: a finished structure that vanished at full health without a
--- demolition record is either a one-shot enemy kill or an owner demolition whose
--- intent never reached the mod. Bounded, so a lost base cannot flood the log -
--- the next game log answers the question the last one could not.
function ScanMemory.ExplainUnmarkedLoss(domain, rec)
    if (domain.UnmarkedLossLogs or 0) >= 5 then
        return
    end
    if not rec.Bp or rec.BeingBuilt then
        return
    end
    if type(rec.Hp) ~= "number" or rec.Hp < 0.99 then
        return
    end

    -- The entity id is read here rather than through Approval.Key: this helper is
    -- declared before Approval (Lua 5.0 scoping lint).
    local idOk, unitId = pcall(function()
        return rec.Unit and rec.Unit.EntityId
    end)
    if not idOk then
        unitId = nil
    end

    domain.UnmarkedLossLogs = (domain.UnmarkedLossLogs or 0) + 1
    LOG(string.format(
        "Supreme Commander Domain E5: %s at (%.1f, %.1f) vanished at full health without a demolition record (snapshot id %s, unit id %s, self-destruct thread %s) - the rebuild keeps its usual rule",
        tostring(rec.Bp),
        rec.Pos[1],
        rec.Pos[3],
        tostring(rec.EntityId),
        tostring(unitId),
        tostring(ScanMemory.IsSelfDestructing(rec.Unit))
    ))
end

function ScanMemory.ExplainUnfinished(domain, rec, pKey)
    if (domain.UnfinishedVanishLogs or 0) >= 5 then
        return
    end
    domain.UnfinishedVanishLogs = (domain.UnfinishedVanishLogs or 0) + 1
    LOG(string.format(
        "Supreme Commander Domain E4: not rebuilding %s at (%.1f, %.1f) in domain %d - it was last seen under construction, never finished, and never built by this domain",
        tostring(rec.Bp or "structure"),
        rec.Pos[1],
        rec.Pos[3],
        domain.Id
    ))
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
    while table.getn(JournalOrder) > K.ModJournalCap do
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

-- Factory detection is blueprint driven (no faction or unit id in this mod):
-- every blueprint carries CategoriesHash/Categories, so a structure record
-- already answers "is this a factory?" without another engine query.
local function BlueprintIsFactory(blueprint)
    if type(blueprint) ~= "table" then
        return false
    end

    local hash = blueprint.CategoriesHash
    if type(hash) == "table" and hash["FACTORY"] then
        return true
    end

    local list = blueprint.Categories
    if type(list) == "table" then
        for index = 1, table.getn(list) do
            if list[index] == "FACTORY" then
                return true
            end
        end
    end

    return false
end

-- E5 + E6 state lives in two tables on purpose: the Sim chunk is already close
-- to Lua 5.0's 200-local limit and every namespace below would otherwise cost
-- a dozen local slots.
--
-- E5: owner-approved demolition (Ctrl+K self-destruct, or reclaim of a live
-- structure by its own army) must never be rebuilt. The intent is recorded the
-- player asks for self-destruct, timed or instant (hook/lua/SimCallbacks.lua calls
-- MarkOwnerSelfDestruct before FAF's ToggleSelfDestruct) or the moment a reclaim
-- completes on a tracked structure (Unit:AddUnitCallback "OnReclaimed"), and it
-- is consumed when the structure disappears from the snapshot.
--
-- E6: factory queue snapshot and restore. The Sim side of FAF exposes the
-- production queue as the factory's command queue (lua/sim/commands/
-- copy-queue.lua reads it exactly this way) and reissuing is IssueBuildFactory.
-- Repeat cannot be captured: only UserUnit (UI) has IsRepeatQueue, so a restored
-- factory never pretends to know the old repeat state.
local Approval = {
    Cap = 256,              -- veto entries (owner-approved demolition), by EntityId
    Ticks = 600,            -- an entity veto older than 60 s is dropped
    -- A reclaim can be stopped again (the player cancels the order). Its record
    -- is refreshed by every scan pass while the reclaim runs, so it only has to
    -- outlive a pass or two - keeping it for a minute could suppress the rebuild
    -- of a building the owner stopped reclaiming and an enemy then destroyed.
    ReclaimTicks = 4,
    LogLimit = 5,
    Logs = 0,
    -- v52: bounded proof that the self-destruct intent arrives at all. The
    -- previous release could not tell "nothing was demolished" from "the hook
    -- never ran", and the report gave us no way to see which.
    IntentLogLimit = 10,
    IntentLogs = 0,
    Entries = {},
    -- The rebuild list is keyed by CELL, so a demolition must be keyed by cell
    -- too: an entity id alone cannot cancel a pending rebuild entry, and a
    -- structure that is gone takes its entity id with it.
    PositionCap = 512,
    PositionTicks = 240,    -- ~20 minutes at the 5 s scan cadence
    Positions = {},
    -- A second Ctrl+K cancels the countdown. FAF clears `SelfDestructThread` in
    -- that case, but the engine truth must never override an explicit cancel, so
    -- the cancel is remembered per EntityId until the unit dies or the record
    -- expires.
    Cancelled = {},
    CancelledTicks = 12,    -- one scan pass is enough; kept shorter than Ticks

    QueueCap = 32,          -- production orders remembered per factory
    QueueEntries = {},
    QueueCount = 0,

    -- v55: a rebuilt building used to come back EMPTY. The production queue was
    -- E6's business, but the rally point the player set for a factory, and the
    -- move/patrol/attack markers on any other building, were simply gone. Both are
    -- plain data the engine exposes to Sim (`GetRallyPoint`, `GetCommandQueue`), so
    -- remembering and re-issuing them cannot desync anything.
    OrderCap = 32,
    OrderEntries = {},
    OrderCount = 0,
    OrderLogLimit = 5,
    OrderLogs = 0,

    -- v55: the engineers that were assisting a building. Sim has no "who assists
    -- this" query, but an assisting engineer carries a Guard command in its queue,
    -- so one queue read per engineer per pass answers it.
    AssistCap = 32,
    AssistEntries = {},
    AssistCount = 0,
    AssistLogLimit = 5,
    AssistLogs = 0,
}

function Approval.Key(unit)
    if unit == nil then
        return false
    end

    local readOk, id = pcall(Cascade.Read.EntityId, unit)
    if not readOk then
        return false
    end
    -- FAF returns the entity id as a decimal string ("158"); tables here are
    -- keyed by the number.
    return tonumber(id) or false
end

function Approval.Record(unit, reason)
    local key = Approval.Key(unit)
    if not key then
        return false
    end

    -- Bounded memory: drop the oldest record when the table is full. Scans are
    -- the only consumer, so this is a safety valve rather than normal traffic.
    local count = 0
    for _ in pairs(Approval.Entries) do
        count = count + 1
    end
    if count >= Approval.Cap then
        local oldestKey, oldestTick = false, false
        for id, entry in pairs(Approval.Entries) do
            if not oldestTick or entry.Tick < oldestTick then
                oldestKey, oldestTick = id, entry.Tick
            end
        end
        if oldestKey then
            Approval.Entries[oldestKey] = nil
        end
    end

    local fresh = Approval.Entries[key] == nil
    Approval.Entries[key] = {
        Tick = JobsTickCounter,
        Reason = reason,
        Ticks = (reason == "owner reclaim") and Approval.ReclaimTicks or Approval.Ticks,
    }
    -- The same intent is recorded per cell: that is the record a pending
    -- rebuild entry is matched against, and it survives the unit object.
    Approval.RecordPosition(Approval.PositionOf(unit), reason, key)
    -- [DESYNC-TRACE] a veto changes what the mod rebuilds later without any
    -- order being issued now. A reclaim refreshes its own record every pass, so
    -- only the pass that created the veto is traced.
    if fresh then
        Trace.Note("veto", unit, Approval.PositionOf(unit), reason)
    end
    return true
end

function Approval.Clear(unit)
    local key = Approval.Key(unit)
    if not key then
        return false
    end

    local entry = Approval.Entries[key]
    if entry == nil then
        return false
    end

    Approval.Entries[key] = nil
    Approval.DropPosition(Approval.PositionOf(unit))
    if entry.Reason == "self-destruct" then
        -- FAF cleared the countdown: the next loss of this unit is an accident.
        Approval.RecordCancel(unit)
    end

    return true
end

-- Returns the recorded reason ("self-destruct" / "owner reclaim") or false.
function Approval.Consume(entityId)
    if type(entityId) ~= "number" then
        return false
    end

    local entry = Approval.Entries[entityId]
    if entry == nil then
        return false
    end

    Approval.Entries[entityId] = nil
    return entry.Reason or "owner demolition"
end

function Approval.RecordCancel(unit)
    local key = Approval.Key(unit)
    if not key then
        return false
    end

    Approval.Cancelled[key] = JobsTickCounter
    return true
end

--- True when the owner cancelled a running self-destruct; the record is consumed
--- by the vanished-structure check so it cannot suppress a later, real loss.
function Approval.WasCancelled(entityId)
    if type(entityId) ~= "number" then
        return false
    end

    if Approval.Cancelled[entityId] == nil then
        return false
    end

    Approval.Cancelled[entityId] = nil
    return true
end

-- Unit:GetPosition() may throw for a unit that is already dying, so every read
-- goes through pcall and a missing position simply means "nothing to key on".
function Approval.PositionOf(unit)
    if unit == nil then
        return false
    end

    local ok, position = pcall(Cascade.Read.Position, unit)
    if not ok or type(position) ~= "table" then
        return false
    end

    local x, z = position[1], position[3]
    if type(x) ~= "number" or type(z) ~= "number" then
        return false
    end

    return { x, 0, z }
end

function Approval.RecordPosition(position, reason, entityId)
    if type(position) ~= "table" then
        return false
    end

    local key = PositionKey(position)
    if Approval.Positions[key] == nil then
        local count = 0
        for _ in pairs(Approval.Positions) do
            count = count + 1
        end
        if count >= Approval.PositionCap then
            local oldestKey, oldestTick = false, false
            for id, entry in pairs(Approval.Positions) do
                if not oldestTick or entry.Tick < oldestTick then
                    oldestKey, oldestTick = id, entry.Tick
                end
            end
            if oldestKey then
                Approval.Positions[oldestKey] = nil
            end
        end
    end

    Approval.Positions[key] = {
        Tick = JobsTickCounter,
        Reason = reason,
        EntityId = entityId,
        Ticks = (reason == "owner reclaim") and Approval.ReclaimTicks or Approval.PositionTicks,
    }
    return true
end

--- Demolition reason recorded for this cell, or false. An expired record is
--- dropped on read, so a cell cannot stay blacklisted by accident.
function Approval.CheckPosition(position)
    if type(position) ~= "table" then
        return false
    end

    local key = PositionKey(position)
    local entry = Approval.Positions[key]
    if entry == nil then
        return false
    end
    if JobsTickCounter - entry.Tick > (entry.Ticks or Approval.PositionTicks) then
        Approval.Positions[key] = nil
        return false
    end

    return entry.Reason or "owner demolition"
end

--- Drops the record for this cell unconditionally (explicit cancel).
function Approval.DropPosition(position)
    if type(position) ~= "table" then
        return false
    end

    local key = PositionKey(position)
    if Approval.Positions[key] == nil then
        return false
    end

    Approval.Positions[key] = nil
    return true
end

--- Drops the record when ANOTHER structure occupies the cell: the owner rebuilt
--- there, so a later loss of that building is an ordinary loss again.
function Approval.ClearPosition(position, entityId)
    if type(position) ~= "table" then
        return false
    end

    local key = PositionKey(position)
    local entry = Approval.Positions[key]
    if entry == nil then
        return false
    end
    if entityId ~= nil and entry.EntityId == entityId then
        return false
    end

    Approval.Positions[key] = nil
    return true
end

function Approval.PruneCancelled()
    for key, tick in pairs(Approval.Cancelled) do
        if JobsTickCounter - tick > Approval.CancelledTicks then
            Approval.Cancelled[key] = nil
        end
    end
    -- v67: the "this cancel already happened in this tick" guard used to grow
    -- with every Ctrl+K cancel for the whole match. It only needs to outlive
    -- the tick in which chained callbacks run.
    for key, tick in pairs(Approval.ClearedPass or {}) do
        if JobsTickCounter - tick > Approval.CancelledTicks then
            Approval.ClearedPass[key] = nil
        end
    end
end

function Approval.PrunePositions()
    for key, entry in pairs(Approval.Positions) do
        if JobsTickCounter - entry.Tick > (entry.Ticks or Approval.PositionTicks) then
            Approval.Positions[key] = nil
        end
    end
end

-- FAF keeps NO flag on a structure that is being reclaimed; the reclaimer holds
-- it in `EntityBeingReclaimed` (lua/sim/Unit.lua, OnStartReclaim). One pass over
-- the owner's engineers per scan therefore catches an owner reclaim even if the
-- per-unit callback never fires.
function Approval.ScanOwnerReclaims(owner)
    if Memo ~= false then
        if Memo.ReclaimScanOwner == owner then
            return
        end
        Memo.ReclaimScanOwner = owner
    end

    local brains = ArmyBrains
    if type(brains) ~= "table" or type(brains[owner]) ~= "table" then
        return
    end

    local brain = brains[owner]
    if not IsEngineFunction(brain.GetListOfUnits) or categories == nil or categories.ENGINEER == nil then
        return
    end

    local ok, engineers = pcall(function()
        return brain:GetListOfUnits(categories.ENGINEER, false)
    end)
    if not ok or type(engineers) ~= "table" then
        return
    end

    for _, engineer in pairs(engineers) do
        local target = false
        local readOk = pcall(function()
            if IsEntity(engineer) and not engineer.Dead and engineer.Army == owner
                and IsEngineFunction(engineer.IsUnitState)
                and engineer:IsUnitState("Reclaiming")
            then
                target = engineer.EntityBeingReclaimed
            end
        end)
        if readOk and type(target) == "table" then
            local ownTarget = false
            pcall(function()
                ownTarget = target.Army == owner and IsEntity(target) and not target.Dead
            end)
            if ownTarget then
                Approval.Record(target, "owner reclaim")
            end
        end
    end
end

-- A self-destruct mark is only valid while FAF's five second countdown runs: the
-- unit dies inside that window, so a marked structure that is still alive on a
-- later pass (cancelled, or filtered out of the selection by FAF) must lose the
-- mark instead of vetoing an unrelated rebuild later. A reclaim mark has no
-- thread on the structure, so it stays until the structure disappears.
function Approval.Validate(unit)
    local key = Approval.Key(unit)
    if not key then
        return
    end

    local entry = Approval.Entries[key]
    if entry == nil then
        return
    end
    if entry.Reason ~= "self-destruct" then
        return
    end

    local pendingOk, pending = pcall(function()
        return unit.SelfDestructThread
    end)
    if pendingOk and not pending then
        Approval.Entries[key] = nil
        local position = Approval.PositionOf(unit)
        local cell = position and Approval.Positions[PositionKey(position)]
        if cell and cell.EntityId == key then
            Approval.DropPosition(position)
        end
    end
end

function Approval.Prune()
    for id, entry in pairs(Approval.Entries) do
        if JobsTickCounter - entry.Tick > (entry.Ticks or Approval.Ticks) then
            Approval.Entries[id] = nil
        end
    end
end

--- Records (or cancels) the owner-approved self-destruct of the given units.
--- Called by the SimCallbacks hook *before* FAF's ToggleSelfDestruct runs: FAF
--- keeps a live SelfDestructThread during its five second countdown, so a second
--- Ctrl+K on the same unit cancels the demolition instead of repeating it
--- (lua/selfdestruct.lua).
---@param units Unit[]
---@return number marked, number cleared
---@param instant boolean|nil  -- FAF's noDelay: unit:Kill() with no countdown thread
function MarkOwnerSelfDestruct(units, instant)
    if type(units) ~= "table" then
        return 0, 0
    end


    -- FAF: while one selected unit is counting down, the press only cancels and
    -- starts no other countdown (lua/selfdestruct.lua).
    local cancels = false
    for index = 1, table.getn(units) do
        local readOk, running = pcall(function()
            return units[index].SelfDestructThread
        end)
        cancels = cancels or (readOk and running and not instant)
    end

    local marked, cleared = 0, 0
    for index = 1, table.getn(units) do
        local unit = units[index]
        local aliveOk, alive = pcall(function()
            return IsEntity(unit) and not unit.Dead
        end)
        if aliveOk and alive then
            local key = Approval.Key(unit)
            local pendingOk, pending = pcall(function()
                return unit.SelfDestructThread
            end)
            if pendingOk and pending and not instant then
                -- This click toggles an already running countdown off.
                if Approval.Clear(unit) then
                    cleared = cleared + 1
                    -- v54: more than one wrapper can be alive at once (another mod
                    -- may chain ours on the SimCallbacks table). The second one
                    -- would see no countdown left and mark the cell again, turning
                    -- the cancel back into a demolition - remember the clear for
                    -- this pass.
                    Approval.ClearedPass = Approval.ClearedPass or {}
                    Approval.ClearedPass[tostring(key)] = JobsTickCounter
                end
            elseif not cancels
                and (instant or (Approval.ClearedPass or {})[tostring(key)] ~= JobsTickCounter)
                and Approval.Record(unit, "self-destruct")
            then
                marked = marked + 1
            end
        end
    end

    if marked > 0 and Approval.IntentLogs < Approval.IntentLogLimit then
        Approval.IntentLogs = Approval.IntentLogs + 1
        LOG(string.format(
            "Supreme Commander Domain E5: owner self-destruct intent recorded for %d unit(s) (%d cancelled) - those cells are not rebuilt",
            marked,
            cleared
        ))
    end

    return marked, cleared
end

function Approval.NoteCallback(name, unit)
    Approval.CallbackLogs = Approval.CallbackLogs or {}
    local count = Approval.CallbackLogs[name] or 0
    if count >= Approval.LogLimit then
        return
    end
    Approval.CallbackLogs[name] = count + 1
    LOG(string.format("Supreme Commander Domain E5: %s recorded the owner's demolition of unit %s",
        name, tostring(Approval.Key(unit))))
end

function Approval.IsOwnerReclaiming(unit)
    local key = Approval.Key(unit)
    local entry = key and Approval.Entries[key]
    return entry ~= nil and entry ~= false and entry.Reason == "owner reclaim"
end

-- v63: the contract with Platoon Squad Generator. PSG publishes one global
-- table, PSGFactoryBridge; this mod only reads it. rawget: FAF raises on an
-- unknown global, and PSG creates the table after this file has loaded.
function Approval.BridgeProblem(reason)
    if not Approval.BridgeProblemLogged then
        Approval.BridgeProblemLogged = true
        LOG("Supreme Commander Domain PSG: bridge ignored - " .. tostring(reason))
    end
end

function Approval.Bridge()
    local found = false
    local ok, failure = pcall(function()
        local bridge = rawget(_G, "PSGFactoryBridge")
        if bridge == nil then
            return
        end
        if bridge.version ~= 1 or not IsEngineFunction(bridge.Owns)
            or not IsEngineFunction(bridge.Notify)
        then
            error("unsupported bridge version " .. tostring(bridge.version))
        end
        found = bridge
    end)
    if not ok then
        Approval.BridgeProblem(failure)
        return false
    end
    if found and not Approval.BridgeSeen then
        Approval.BridgeSeen = true
        LOG("Supreme Commander Domain PSG: bridge=found version=1")
    end
    return found
end

--- inGroup, queue for the factory on this cell; false, false without PSG.
function Approval.BridgeOwns(army, position)
    local bridge = Approval.Bridge()
    if not bridge then
        return false, false
    end
    local ok, inGroup, queue = pcall(bridge.Owns, army, position[1], position[3])
    if not ok then
        Approval.BridgeProblem("Owns failed: " .. tostring(inGroup))
        return false, false
    end
    return inGroup == true, queue == true
end

function Approval.BridgeNotify(event, domain, position, unit)
    local bridge = Approval.Bridge()
    if not bridge then
        return
    end
    local ok, failure = pcall(bridge.Notify, event, domain.Owner, position[1], position[3], unit)
    if not ok then
        Approval.BridgeProblem("Notify failed: " .. tostring(failure))
        return
    end
    -- [DESYNC-TRACE] the only call from this mod's Sim code into another mod's
    -- Sim code (PSG's PFGFactoryBridge.Notify): whatever PSG does with it is
    -- shared state, so the call itself has to be comparable in both logs.
    Trace.Note("psg", unit, position, tostring(event))
    Approval.BridgeLogs = (Approval.BridgeLogs or 0) + 1
    if Approval.BridgeLogs <= 40 then
        LOG(string.format("Supreme Commander Domain PSG: event=%s army %d domain %d at (%.1f, %.1f)",
            event, domain.Owner, domain.Id, position[1], position[3]))
    end
end

--- Ends the request PSG was told about; at most one final event per job.
function Approval.BridgeClose(domain, job, event, unit)
    if job.BridgeOpen then
        job.BridgeOpen = false
        Approval.BridgeNotify(event, domain, job.Pos, unit)
    end
end

-- Installs the reclaim veto once per tracked structure. FAF calls
-- Unit:OnReclaimed(reclaimer) when a reclaim finishes (lua/sim/Unit.lua), which
-- is exactly the "the owner took this building away on purpose" signal.
--- v67: shared callbacks instead of a fresh closure per structure. Every new
--- building used to keep two closures (reclaim + death) alive on its unit table
--- for its whole lifetime; two shared functions have one closure in total.
function Approval.SameArmy(claimedUnit, reclaimer)
    return reclaimer ~= nil and claimedUnit ~= nil
        and reclaimer.Army == claimedUnit.Army
end

function Approval.OnReclaimedCallback(claimedUnit, reclaimer)
    local armyOk, sameArmy = pcall(Approval.SameArmy, claimedUnit, reclaimer)
    if armyOk and sameArmy then
        Approval.Record(claimedUnit, "owner reclaim")
        Approval.NoteCallback("OnReclaimed", claimedUnit)
    end
end

function Approval.AddUnitCallback(unit, callback, kind)
    return unit:AddUnitCallback(callback, kind)
end

function Approval.EnsureReclaimVeto(unit)
    if unit == nil or unit.__supremeDomainReclaimVeto then
        return
    end

    if not IsEngineFunction(unit.AddUnitCallback) then
        return
    end

    unit.__supremeDomainReclaimVeto = true
    pcall(Approval.AddUnitCallback, unit, Approval.OnReclaimedCallback, "OnReclaimed")
end

--- v52: the scan diff is up to one pass late, and a structure that dies between
--- two scans may be gone - entity and countdown thread included - by the time the
--- snapshot is compared. FAF calls Unit:OnKilled for every structure that dies
--- (lua/sim/Unit.lua) while the SelfDestructThread of a Ctrl+K countdown is still
--- on the unit, so the demolition is recorded at the moment of death instead of
--- five seconds later.
function Approval.EnsureDeathVeto(unit)
    if unit == nil or unit.__supremeDomainDeathVeto then
        return
    end

    if not IsEngineFunction(unit.AddUnitCallback) then
        return
    end

    unit.__supremeDomainDeathVeto = true
    pcall(Approval.AddUnitCallback, unit, Approval.OnKilledCallback, "OnKilled")
end

function Approval.OnKilledCallback(deadUnit)
    if ScanMemory.IsSelfDestructing(deadUnit) then
        Approval.Record(deadUnit, "self-destruct")
        Approval.NoteCallback("OnKilled", deadUnit)
    end
end

function Approval.ReadOrders(unit)
    local ok, queue = pcall(Cascade.Read.CommandQueue, unit)
    if not ok or type(queue) ~= "table" then
        return false
    end

    local orders = {}
    local total = table.getn(queue)
    for index = 1, total do
        local order = queue[index]
        if type(order) == "table" and type(order.blueprintId) == "string" then
            local last = orders[table.getn(orders)]
            if last ~= nil and last.BlueprintId == order.blueprintId then
                last.Count = last.Count + 1
            else
                table.insert(orders, { BlueprintId = order.blueprintId, Count = 1 })
                if table.getn(orders) >= Approval.QueueCap then
                    break
                end
            end
        end
    end

    return orders
end

function Approval.ReadInProgress(unit)
    local ok, built = pcall(function()
        return unit.UnitBeingBuilt
    end)
    if not ok or built == nil then
        return false
    end

    local bpOk, blueprint = pcall(function()
        return built:GetBlueprint()
    end)
    if not bpOk or type(blueprint) ~= "table" or not blueprint.BlueprintId then
        return false
    end

    local progress = 0
    local progressOk, fraction = pcall(function()
        return built:GetFractionComplete()
    end)
    if progressOk and type(fraction) == "number" then
        progress = fraction
    end

    return { BlueprintId = blueprint.BlueprintId, Progress = progress }
end

function Approval.EvictOldestQueue()
    local oldestKey, oldestTick = false, false
    for key, entry in pairs(Approval.QueueEntries) do
        if not oldestTick or entry.Tick < oldestTick then
            oldestKey, oldestTick = key, entry.Tick
        end
    end
    if oldestKey then
        Approval.QueueEntries[oldestKey] = nil
        Approval.QueueCount = Approval.QueueCount - 1
    end
end

--- Compact, comparable text of the production a rebuilt factory will be told to
--- build. Two clients that captured the same queue produce the same text, so a
--- diverging `queue`/`queue-take` line in two logs is a real difference and not
--- a formatting artefact.
function Approval.QueuePlanText(entry)
    local parts = {}
    local built = entry.BeingBuilt
    if built and built.BlueprintId then
        table.insert(parts, built.BlueprintId .. "x1")
    end

    local orders = entry.Orders or {}
    local total = table.getn(orders)
    local shown = 0
    for index = 1, total do
        if shown >= 4 then
            break
        end
        local order = orders[index]
        if type(order.BlueprintId) == "string" then
            shown = shown + 1
            table.insert(parts, order.BlueprintId .. "x" .. string.format("%d", order.Count or 1))
        end
    end
    if total > shown then
        table.insert(parts, "+" .. string.format("%d", total - shown))
    end

    if table.getn(parts) == 0 then
        return "-"
    end

    return table.concat(parts, "+")
end

function Approval.CaptureQueue(domain, unit, rec)
    if rec.IsFactory ~= true then
        return
    end

    -- Never snapshot a factory that is still being rebuilt (or is the target of
    -- an active rebuild job): its empty queue would overwrite the remembered one
    -- before Approval.RestoreQueue gets to reissue it.
    if rec.BeingBuilt then
        return
    end
    if DomainJobs(domain)["rebuild:" .. PositionKey(rec.Pos)] ~= nil then
        return
    end

    local orders = Approval.ReadOrders(unit)
    if orders == false then
        return
    end

    local key = PositionKey(rec.Pos)
    local had = Approval.QueueEntries[key] ~= nil

    if table.getn(orders) == 0 then
        -- The player emptied the queue: nothing to restore later.
        if had then
            Approval.QueueEntries[key] = nil
            Approval.QueueCount = Approval.QueueCount - 1
        end
        return
    end

    local inProgress = Approval.ReadInProgress(unit)
    if inProgress and inProgress.BlueprintId and table.getn(orders) > 0 then
        -- v46: FAF keeps the unit a factory is building as the FIRST command of
        -- its queue, so ReadOrders sees it too. Reissuing both put the same unit
        -- into the rebuilt factory twice (one order that was already running and
        -- one fresh one), which is the "the queue restored itself twice" the
        -- player saw. The head is dropped here and reissued once as in-progress.
        local head = orders[1]
        if head.BlueprintId == inProgress.BlueprintId then
            head.Count = head.Count - 1
            if head.Count <= 0 then
                table.remove(orders, 1)
            end
        end
    end

    if had then
        local entry = Approval.QueueEntries[key]
        local before = entry.Plan
        entry.Orders = orders
        entry.BeingBuilt = inProgress
        entry.Tick = JobsTickCounter
        entry.Plan = Approval.QueuePlanText(entry)
        -- [DESYNC-TRACE] the queue of this factory changed: the same line must
        -- appear in every client's log, otherwise the clients remember different
        -- production before the structure is even lost.
        if entry.Plan ~= before then
            Trace.Note("queue-take", unit, rec.Pos, entry.Plan)
        end
        return
    end

    if Approval.QueueCount >= 64 then
        Approval.EvictOldestQueue()
    end

    local entry = {
        Orders = orders,
        BeingBuilt = inProgress,
        BlueprintId = rec.Bp,
        DomainId = domain.Id,
        Tick = JobsTickCounter,
    }
    entry.Plan = Approval.QueuePlanText(entry)
    Approval.QueueEntries[key] = entry
    Approval.QueueCount = Approval.QueueCount + 1
    JobsMetrics.FactoryQueuesCaptured = JobsMetrics.FactoryQueuesCaptured + 1
    -- [DESYNC-TRACE] first capture of this cell's production.
    Trace.Note("queue-take", unit, rec.Pos, entry.Plan)
end

function Approval.ForgetQueue(position)
    local key = PositionKey(position)
    if Approval.QueueEntries[key] ~= nil then
        Approval.QueueEntries[key] = nil
        Approval.QueueCount = Approval.QueueCount - 1
    end
end

function Approval.RestoreQueue(domain, job, target)
    if not target or job == nil then
        return false
    end

    local key = PositionKey(job.Pos)
    local entry = Approval.QueueEntries[key]
    if entry == nil then
        return false
    end

    -- Consume the entry either way: a restore may happen at most once.
    Approval.QueueEntries[key] = nil
    Approval.QueueCount = Approval.QueueCount - 1

    local plan = entry.Plan or Approval.QueuePlanText(entry)
    local readOk, blueprint = pcall(function()
        return target:GetBlueprint()
    end)
    if not readOk or not BlueprintIsFactory(blueprint) then
        -- [DESYNC-TRACE] a skip is a decision too, and one of the two logs will
        -- not contain the matching `queue` line if the clients disagree here.
        Trace.Note("queue-skip", target, job.Pos, "not-factory " .. plan)
        return false
    end

    -- The bridge answer is another mod's Sim code, so it is written down before
    -- it decides anything: with the same input the two clients must get the same
    -- answer, and the log now shows what each of them asked and got.
    local inGroup, psgQueue = Approval.BridgeOwns(domain.Owner, job.Pos)
    if psgQueue then
        Trace.Note("queue-skip", target, job.Pos, "psg-owns " .. plan)
        LOG(string.format(
            "Supreme Commander Domain PSG: queue left to PSG (army %d domain %d at (%.1f, %.1f))",
            domain.Owner, domain.Id, job.Pos[1], job.Pos[3]))
        return false
    end

    Trace.Note("queue-decide", target, job.Pos, string.format(
        "psg=%s/%s %s",
        inGroup and "group" or "-",
        psgQueue and "queue" or "-",
        plan))

    local issueOk, issue = pcall(function()
        return IssueBuildFactory
    end)
    if not issueOk or not IsEngineFunction(issue) then
        Trace.Note("queue-skip", target, job.Pos, "no-issue-api " .. plan)
        return false
    end

    local restored = 0
    local built = entry.BeingBuilt
    if built and built.BlueprintId then
        if pcall(issue, { target }, built.BlueprintId, 1) then
            restored = restored + 1
        end
    end

    local orders = entry.Orders or {}
    for index = 1, table.getn(orders) do
        local order = orders[index]
        if type(order.BlueprintId) == "string" then
            local count = order.Count or 1
            if pcall(issue, { target }, order.BlueprintId, count) then
                restored = restored + count
            end
        end
    end

    -- [DESYNC-TRACE] production orders re-issued into a rebuilt factory: the
    -- normal log stops after five, the trace stops after its own cap. The count
    -- alone cannot be compared - the blueprint sequence can, so it is in the line.
    Trace.Note("queue", target, job.Pos, string.format("%d/%s", restored, plan))
    JobsMetrics.FactoryQueuesRestored = JobsMetrics.FactoryQueuesRestored + 1
    JobsMetrics.FactoryOrdersRestored = JobsMetrics.FactoryOrdersRestored + restored
    if Approval.Logs < Approval.LogLimit then
        Approval.Logs = Approval.Logs + 1
        LOG(string.format(
            "Supreme Commander Domain E6: restored %d production orders in rebuilt factory of domain %d at (%.1f, %.1f)%s",
            restored,
            domain.Id,
            job.Pos[1],
            job.Pos[3],
            built and built.BlueprintId and " (in-progress unit restarted from 0%)" or ""
        ))
    end

    return restored > 0
end

--- v55: the rally point of a factory as plain numbers, `false` when it has none.
function Approval.ReadRally(unit)
    if unit == nil then
        return false
    end
    local ok, rally = pcall(Cascade.Read.RallyPoint, unit)
    if not ok or type(rally) ~= "table" then
        return false
    end
    if not IsFiniteNumber(rally[1]) or not IsFiniteNumber(rally[3]) then
        return false
    end
    return { rally[1], rally[2] or 0, rally[3] }
end

--- v55: FAF keeps command names in /lua/sim/commands/shared.lua - Sim queue
--- entries carry a numeric `commandType` (2 = Move, 9 = Attack, 13 = Guard,
--- 16 = Patrol), so the name has to be looked up rather than guessed.
function Approval.CommandTypeName(command)
    if type(command) ~= "table" then
        return false
    end

    local named = command.type or command.Type
    if type(named) == "string" then
        return named
    end

    local code = command.commandType
    if type(code) ~= "number" then
        return false
    end

    if Approval.CommandNames == nil then
        local ok, shared = pcall(function()
            return import("/lua/sim/commands/shared.lua")
        end)
        local table_ = false
        if ok and type(shared) == "table" then
            table_ = shared.UnitQueueDataToCommand
        end
        Approval.CommandNames = type(table_) == "table" and table_ or {}
    end

    local entry = Approval.CommandNames[code]
    if type(entry) == "table" and type(entry.Type) == "string" then
        return entry.Type
    end
    return false
end

--- v55: the standing orders of a structure (move / patrol / attack / guard), capped.
--- Production orders are E6's: `CaptureQueue` already remembers those.
function Approval.ReadStandingOrders(unit)
    local ok, queue = pcall(Cascade.Read.CommandQueue, unit)
    if not ok or type(queue) ~= "table" then
        return {}
    end

    local orders = {}
    for index = 1, table.getn(queue) do
        local command = queue[index]
        local kind = Approval.CommandTypeName(command)
        if kind == "Move" or kind == "Patrol" or kind == "Attack" or kind == "Guard" then
            local position = command.Position or command.position
            local target = command.target or command.Target
            local record = false
            if type(position) == "table" and IsFiniteNumber(position[1])
                and IsFiniteNumber(position[3])
            then
                record = { Kind = kind, Pos = { position[1], position[2] or 0, position[3] } }
            elseif IsFiniteNumber(command.x) and IsFiniteNumber(command.z) then
                -- Sim queue entries of a move order carry flat x/y/z fields.
                record = { Kind = kind, Pos = { command.x, command.y or 0, command.z } }
            elseif target ~= nil then
                record = { Kind = kind, Target = target }
            end
            if record then
                table.insert(orders, record)
                if table.getn(orders) >= 12 then
                    break
                end
            end
        end
    end

    return orders
end

--- v55: what is this engineer guarding right now? Returns the guarded unit or false.
function Approval.ReadGuardTarget(unit)
    if unit == nil then
        return false
    end
    local ok, queue = pcall(Cascade.Read.CommandQueue, unit)
    if not ok or type(queue) ~= "table" then
        return false
    end

    for index = 1, table.getn(queue) do
        local command = queue[index]
        if Approval.CommandTypeName(command) == "Guard" then
            local target = command.target or command.Target
            if target ~= nil then
                return target
            end
        end
    end

    return false
end

--- v55: remember the rally point and standing orders of one structure.
function Approval.CaptureOrders(domain, rec)
    local unit = rec and rec.Unit
    if unit == nil or rec.BeingBuilt then
        return false
    end

    local key = PositionKey(rec.Pos)
    local previous = Approval.OrderEntries[key]

    -- v63: a new building (it already has a default rally) must not overwrite
    -- what the lost one was told before the open request has restored it.
    if previous ~= nil and previous.Unit ~= unit
        and DomainJobs(domain)["rebuild:" .. key] ~= nil
    then
        return false
    end

    -- A command queue read per structure per pass was measurable in the scan
    -- budget (test_performance_scaling), and standing orders do not change every
    -- five seconds, so the queue is sampled once a minute; between samples the
    -- last sample of THIS unit is reused. A different unit on the same cell (a
    -- rebuilt foundation) never inherits the sample - what it inherits is the
    -- restore below.
    local due = unit.__supremeDomainOrderDue
    local orders = {}
    if due == nil or JobsTickCounter >= due then
        -- The first repeat is spread by EntityId so a whole base does not fall
        -- due in the same pass.
        local delay = 12
        if due == nil then
            local id = Approval.Key(unit) or 0
            delay = 1 + id - 12 * math.floor(id / 12)
        end
        unit.__supremeDomainOrderDue = JobsTickCounter + delay
        orders = Approval.ReadStandingOrders(unit)
    elseif previous ~= nil and previous.Unit == unit then
        orders = previous.Orders or {}
    end

    local rally = Approval.ReadRally(unit)
    if not rally and table.getn(orders) == 0 then
        -- v55: a fresh foundation stands empty for a pass or two before the
        -- rebuild request closes on it, and its markers are exactly what that
        -- completion has to restore. Only an entry that stayed empty is forgotten.
        if previous ~= nil then
            if previous.EmptySince == nil then
                previous.EmptySince = JobsTickCounter
                previous.Tick = JobsTickCounter
            elseif JobsTickCounter - previous.EmptySince >= 3 then
                Approval.OrderEntries[key] = nil
                Approval.OrderCount = Approval.OrderCount - 1
            end
        end
        return false
    end

    if Approval.OrderEntries[key] == nil then
        if Approval.OrderCount >= Approval.OrderCap then
            local oldestKey, oldestTick = false, false
            for otherKey, entry in pairs(Approval.OrderEntries) do
                if oldestTick == false or (entry.Tick or 0) < oldestTick then
                    oldestKey, oldestTick = otherKey, entry.Tick or 0
                end
            end
            if oldestKey then
                Approval.OrderEntries[oldestKey] = nil
                Approval.OrderCount = Approval.OrderCount - 1
            end
        end
        Approval.OrderCount = Approval.OrderCount + 1
    end

    JobsMetrics.OrdersCaptured = (JobsMetrics.OrdersCaptured or 0) + 1
    Approval.OrderEntries[key] = {
        Unit = unit,
        Rally = rally,
        Orders = orders,
        Bp = rec.Bp,
        DomainId = domain.Id,
        Tick = JobsTickCounter,
    }
    return true
end

function Approval.ForgetOrders(position)
    local key = PositionKey(position)
    if Approval.OrderEntries[key] ~= nil then
        Approval.OrderEntries[key] = nil
        Approval.OrderCount = Approval.OrderCount - 1
    end
end

--- v55: re-issue what the lost building was told to do. Consumed exactly once.
function Approval.RestoreOrders(domain, job, target)
    if target == nil or job == nil then
        return 0
    end

    local key = PositionKey(job.Pos)
    local entry = Approval.OrderEntries[key]
    if entry == nil then
        return 0
    end
    Approval.OrderEntries[key] = nil
    Approval.OrderCount = Approval.OrderCount - 1

    local restored = 0
    if entry.Rally then
        local rallyOk, issueRally = pcall(function()
            return IssueFactoryRallyPoint
        end)
        if rallyOk and IsEngineFunction(issueRally) then
            if pcall(issueRally, { target }, entry.Rally) then
                restored = restored + 1
            end
        end
    end

    -- v63: in a PSG group the Guard order is PSG's to give; the rally stays ours.
    local psgFactory = false
    local bpOk, blueprint = pcall(function()
        return target:GetBlueprint()
    end)
    if bpOk and BlueprintIsFactory(blueprint) then
        psgFactory = Approval.BridgeOwns(domain.Owner, job.Pos)
    end

    local orders = entry.Orders or {}
    for index = 1, table.getn(orders) do
        local order = orders[index]
        local name = false
        if order.Kind == "Move" then
            name = "IssueMove"
        elseif order.Kind == "Patrol" then
            name = "IssuePatrol"
        elseif order.Kind == "Attack" then
            name = "IssueAttack"
        elseif order.Kind == "Guard" and psgFactory then
            LOG(string.format(
                "Supreme Commander Domain PSG: guard order left to PSG (army %d domain %d at (%.1f, %.1f))",
                domain.Owner, domain.Id, job.Pos[1], job.Pos[3]))
        elseif order.Kind == "Guard" then
            name = "IssueGuard"
        end
        if name then
            local readOk, issue = pcall(function()
                if name == "IssueMove" then return IssueMove end
                if name == "IssuePatrol" then return IssuePatrol end
                if name == "IssueAttack" then return IssueAttack end
                return IssueGuard
            end)
            local argument = order.Pos
            if name == "IssueAttack" or name == "IssueGuard" then
                argument = order.Target
            end
            if readOk and IsEngineFunction(issue) and argument ~= nil
                and pcall(issue, { target }, argument)
            then
                restored = restored + 1
            end
        end
    end

    if restored > 0 then
        Trace.Note("restore", target, job.Pos, restored)
        JobsMetrics.StandingOrdersRestored = (JobsMetrics.StandingOrdersRestored or 0) + restored
        if Approval.OrderLogs < Approval.OrderLogLimit then
            Approval.OrderLogs = Approval.OrderLogs + 1
            LOG(string.format(
                "Supreme Commander Domain E6: restored %d rally/standing order(s) on the rebuilt building of domain %d at (%.1f, %.1f)",
                restored,
                domain.Id,
                job.Pos[1],
                job.Pos[3]
            ))
        end
    end

    return restored
end

--- v55: one queue read per engineer per pass tells who guards which building.
function Approval.CaptureAssists(domain)
    if Memo ~= false then
        if Memo.AssistsCaptured then
            return
        end
        Memo.AssistsCaptured = true
    end

    -- Guard relationships change when a player moves engineers around, not every
    -- five seconds, and one queue read per engineer per pass was measurable in the
    -- scan budget (test_performance_scaling): read them every eighth pass instead.
    local interval = 8
    if Approval.AssistScanPass ~= nil
        and JobsTickCounter - Approval.AssistScanPass < interval
    then
        return
    end
    Approval.AssistScanPass = JobsTickCounter

    local owner = domain and domain.Owner
    if owner == nil then
        return
    end

    local brainOk, brain = pcall(function()
        return ArmyBrains[owner]
    end)
    if not brainOk or brain == nil then
        return
    end

    local listOk, engineers = pcall(function()
        return brain:GetListOfUnits(categories.ENGINEER, false)
    end)
    if not listOk or type(engineers) ~= "table" then
        return
    end

    local scanned = 0
    for _, engineer in pairs(engineers) do
        scanned = scanned + 1
        if scanned > 256 then
            break
        end
        -- An idle engineer cannot be guarding anything, and in a big base most
        -- engineers are idle: one cheap state read per engineer keeps the queue
        -- reads down to the few units that actually have an order.
        local idleOk, idle = pcall(function()
            return engineer.Idle
        end)
        if IsEntity(engineer) and not engineer.Dead
            and not (idleOk and idle == true)
        then
            local guarded = Approval.ReadGuardTarget(engineer)
            if guarded then
                local posOk, position = pcall(function()
                    return guarded:GetPosition()
                end)
                if posOk and type(position) == "table" and IsFiniteNumber(position[1]) then
                    local key = PositionKey(position)
                    local entry = Approval.AssistEntries[key]
                    if entry == nil then
                        if Approval.AssistCount >= Approval.AssistCap then
                            local oldestKey, oldestTick = false, false
                            for otherKey, other in pairs(Approval.AssistEntries) do
                                if oldestTick == false or (other.Tick or 0) < oldestTick then
                                    oldestKey, oldestTick = otherKey, other.Tick or 0
                                end
                            end
                            if oldestKey then
                                Approval.AssistEntries[oldestKey] = nil
                                Approval.AssistCount = Approval.AssistCount - 1
                            end
                        end
                        entry = { Units = {}, Tick = JobsTickCounter }
                        Approval.AssistEntries[key] = entry
                        Approval.AssistCount = Approval.AssistCount + 1
                    end
                    entry.Tick = JobsTickCounter
                    if table.getn(entry.Units) < 8 then
                        table.insert(entry.Units, engineer)
                    end
                end
            end
        end
    end
end

--- v55: the new building inherits the engineers that were assisting the old one.
function Approval.RestoreAssists(domain, job, target)
    if target == nil or job == nil then
        return 0
    end

    local key = PositionKey(job.Pos)
    local entry = Approval.AssistEntries[key]
    if entry == nil then
        return 0
    end
    Approval.AssistEntries[key] = nil
    Approval.AssistCount = Approval.AssistCount - 1

    local guardOk, issueGuard = pcall(function()
        return IssueGuard
    end)
    if not guardOk or not IsEngineFunction(issueGuard) then
        return 0
    end

    local restored = 0
    local units = entry.Units or {}
    for index = 1, table.getn(units) do
        local engineer = units[index]
        local aliveOk, alive = pcall(function()
            return IsEntity(engineer) and not engineer.Dead
        end)
        if aliveOk and alive and pcall(issueGuard, { engineer }, target) then
            restored = restored + 1
        end
    end

    if restored > 0 then
        Trace.Note("assist", target, job.Pos, restored)
        JobsMetrics.GuardAssistsRestored = (JobsMetrics.GuardAssistsRestored or 0) + restored
        if Approval.AssistLogs < Approval.AssistLogLimit then
            Approval.AssistLogs = Approval.AssistLogs + 1
            LOG(string.format(
                "Supreme Commander Domain E5: %d assisting engineer(s) sent back to the rebuilt building of domain %d at (%.1f, %.1f)",
                restored,
                domain.Id,
                job.Pos[1],
                job.Pos[3]
            ))
        end
    end

    return restored
end

function Approval.ForgetAssists(position)
    local key = PositionKey(position)
    if Approval.AssistEntries[key] ~= nil then
        Approval.AssistEntries[key] = nil
        Approval.AssistCount = Approval.AssistCount - 1
    end
end

local function DomainPendingRebuilds(domain)
    if type(domain.PendingRebuilds) ~= "table" then
        domain.PendingRebuilds = {}
    end

    return domain.PendingRebuilds
end

-- A demolition must also clear the backlog: a pending rebuild entry for that cell
-- would otherwise promote into a rebuild job a few seconds after the owner
-- destroyed the structure on purpose. Lives on ScanMemory so the scanner keeps
-- its Lua 5.0 upvalue budget (see VAULT.md, v24).
function ScanMemory.DropPendingRebuild(domain, position)
    local pending = DomainPendingRebuilds(domain)
    if table.getn(pending) == 0 then
        return 0
    end

    local key = PositionKey(position)
    local kept = {}
    local dropped = 0
    for index = 1, table.getn(pending) do
        local item = pending[index]
        if PositionKey(item.Pos) == key then
            dropped = dropped + 1
        else
            table.insert(kept, item)
        end
    end

    if dropped > 0 then
        domain.PendingRebuilds = kept
        JobsDirty = true
    end
    return dropped
end

local function IsRebuildJobCompletingNow(domain, job)
    if not job.Target then
        return false
    end
    local rec = domain.Structures and domain.Structures[job.Target]
    if not rec then
        return false
    end
    local aliveRead, alive = pcall(function()
        return IsEntity(job.Target) and not job.Target.Dead
    end)
    return aliveRead and alive and (not rec.BeingBuilt)
end

local function CountUnrebuiltStructures(domain)
    local unrebuilt = table.getn(DomainPendingRebuilds(domain))
    for _, job in pairs(DomainJobs(domain)) do
        if job.Kind == "rebuild" and not job.AdoptedUnfinished
            and not IsRebuildJobCompletingNow(domain, job)
        then
            unrebuilt = unrebuilt + 1
        end
    end
    return unrebuilt
end

local function GetDomainWorkerOfferCap(domain)
    local bonus = domain.RebuildDroughtBonus or 0
    if bonus <= 0 then
        return K.JobWorkerCap
    end

    local unrebuilt = CountUnrebuiltStructures(domain)
    local oneToOneCeiling = math.min(
        K.MaxDynamicJobWorkerCap,
        math.max(K.JobWorkerCap, unrebuilt)
    )
    local cap = K.JobWorkerCap + bonus
    if cap > oneToOneCeiling then
        cap = oneToOneCeiling
    end
    return cap
end

local function GetEffectiveMaxRebuildJobs(domain)
    local offerCap = GetDomainWorkerOfferCap(domain)
    if offerCap > K.MaxRebuildJobsPerDomain then
        return offerCap
    end
    return K.MaxRebuildJobsPerDomain
end

local function GetEffectiveMaxJobs(domain)
    local rebuildCap = GetEffectiveMaxRebuildJobs(domain)
    local needed = rebuildCap + 4
    if needed > K.MaxJobsPerDomain then
        return needed
    end
    return K.MaxJobsPerDomain
end

local function GetEffectiveJobTickBudget(domain)
    local offerCap = GetDomainWorkerOfferCap(domain)
    if offerCap > K.JobTickBudget then
        return offerCap
    end
    return K.JobTickBudget
end

local function GetMaxWorkersForJob(job)
    if job.Kind == "repair" then
        return K.MaxWorkersPerRepairJob
    end
    if job.Kind == "rebuild" and job.Target == false then
        -- Only one builder may walk to place an unplaced foundation.
        return 1
    end

    return K.MaxWorkersPerRebuildJob
end

local ReleaseJobWorker

local function EvictRepairJobForRebuild(domain)
    local jobs = DomainJobs(domain)
    local bestKey = false
    local bestWorkers = 999999

    for key, existing in pairs(jobs) do
        if existing.Kind == "repair" then
            if existing.WorkerCount < bestWorkers
                or (existing.WorkerCount == bestWorkers and (not bestKey or key > bestKey))
            then
                bestKey = key
                bestWorkers = existing.WorkerCount
            end
        end
    end

    if not bestKey then
        return false
    end

    local victim = jobs[bestKey]
    local workers = {}
    for unit in pairs(victim.Workers) do
        table.insert(workers, unit)
    end
    for _, unit in pairs(workers) do
        ReleaseJobWorker(domain, victim, unit, false)
    end
    jobs[bestKey] = nil
    JobsDirty = true
    return true
end

local function CreateJob(domain, key, kind, position, blueprintId, target, anchor)
    local jobs = DomainJobs(domain)
    if jobs[key] then
        return jobs[key]
    end

    -- v63: never repair what the owner is reclaiming right now.
    if kind == "repair" and target and Approval.IsOwnerReclaiming(target) then
        return false
    end

    if kind == "rebuild" then
        local rebuilds = 0
        for _, existing in pairs(jobs) do
            if existing.Kind == "rebuild" then
                rebuilds = rebuilds + 1
            end
        end
        if rebuilds >= GetEffectiveMaxRebuildJobs(domain) then
            return false
        end
    end

    local count = 0
    for _ in pairs(jobs) do
        count = count + 1
    end
    if count >= GetEffectiveMaxJobs(domain) then
        if kind == "rebuild" and EvictRepairJobForRebuild(domain) then
            count = count - 1
        else
            return false
        end
    end

    local job = {
        Key = key,
        Kind = kind,
        DomainId = domain.Id,
        Pos = { position[1], position[2], position[3] },
        BlueprintId = blueprintId or false,
        OrderedBlueprintId = false,
        Target = target or false,
        Workers = {},
        WorkerCount = 0,
        CreatedTick = JobsTickCounter,
        LastProgress = -1,
        LastProgressTick = JobsTickCounter,
        FoundedProgress = false,
        WorkStartedTick = false,
        EverWorked = false,
        AdoptedUnfinished = false,
        NoCapableBuilder = false,
        Anchor = anchor and true or false,
        -- v47 tier cascade (see the constants at the top of the file).
        TierSkip = 0,             -- how many tiers below the request are allowed now
        TierDueTick = false,      -- when the next tier down becomes allowed
        TierUpBp = false,         -- blueprint the rebuild really asks for
        TierInterimBp = false,    -- what was actually ordered instead
        TierPhase = false,        -- "upgrade" while waiting for the interim to grow
        TierOrderedBp = false,    -- blueprint the walking builder was sent to place
        TierPreemptions = 0,      -- walking orders handed to a better engineer
        TierStepBp = false,       -- blueprint of the next upgrade step in place
        TierUpAttempts = 0,       -- upgrade orders tried
        TierUpRetryTick = 0,      -- earliest scan of the next upgrade attempt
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

    -- An adopted unfinished structure (target given) was never lost.
    if kind == "rebuild" and not target and Cascade.HasCategory(blueprintId, "FACTORY") then
        job.BridgeOpen = true
        Approval.BridgeNotify("rebuild", domain, job.Pos)
    end

    return job
end

local function EnqueuePendingRebuild(domain, key, position, blueprintId)
    local jobs = DomainJobs(domain)
    if jobs[key] ~= nil then
        return false
    end

    local pending = DomainPendingRebuilds(domain)
    for index = 1, table.getn(pending) do
        if pending[index].Key == key then
            return false
        end
    end
    if table.getn(pending) >= K.MaxPendingRebuildsPerDomain then
        return false
    end

    table.insert(pending, {
        Key = key,
        Pos = { position[1], position[2], position[3] },
        BlueprintId = blueprintId,
    })
    return true
end

local function JobCapabilityOk(job, unit)
    -- The primary builder of a not-yet-placed rebuild must pass blueprint
    -- resolution (exact match or General.UpgradesFrom predecessor); assisters
    -- of an existing foundation only need universal repair/assist capability.
    if job.Kind == "rebuild" and job.BlueprintId and job.Target == false then
        local resolvedBpId, hopsOrReason = ResolveBuildableBlueprint(unit, job.BlueprintId)
        if not resolvedBpId then
            return false, hopsOrReason, 0
        end

        -- v47: `hops` is how many tiers below the asked-for blueprint this
        -- engineer would have to build. An engineer that can place the asked-for
        -- blueprint itself is always welcome; anybody lower has to wait, and the
        -- wait lets one tier through after a minute, one more every three.
        local hops = hopsOrReason or 0
        if hops > (job.TierSkip or 0)
            and not CanEngineerBuildBlueprint(unit, job.BlueprintId)
        then
            -- The wait is only worth it when somebody in the army could place the
            -- asked-for blueprint: with no such engineer anywhere the order
            -- cascades at once instead of sitting for nobody.
            local domain = Domains[job.DomainId]
            if domain and Cascade.ArmyCanBuild(domain.Owner, job.BlueprintId) then
                return false, "waiting for a higher-tier engineer", hops
            end
        end

        return true, resolvedBpId, hops
    end

    local passed, reason = CanEngineerHandleTask(unit, { Type = "repair" })
    return passed == true, reason, 0
end

local function ExtractIssuedOrderToken(unit, returnedToken)
    if returnedToken ~= nil and returnedToken ~= false then
        return returnedToken
    end

    local queue = Moves.ReadQueue(unit)
    if queue and table.getn(queue) == 1
        and type(queue[1]) == "table"
        and queue[1]._c_object ~= nil
    then
        return queue[1]._c_object
    end

    -- FAF's _G.IssueBuildMobile / Moho IssueRepair & IssueGuard return nil, and
    -- IssueBuildMobile takes ~3 sim ticks to populate GetCommandQueue()
    -- (SimUtils.lua remark). Track via PendingQueueToken until next scan binds
    -- queue[1]._c_object so we never mistake nil for failure and swarm all
    -- free engineers onto a single job (game_28255170).
    return PendingQueueToken
end

--- Cancels the parking move of `unit`. The move belongs to the domain that
--- parked it, which is not necessarily the domain that is hiring now: two zones
--- of the same army share a pool.
function Moves.Release(unit)
    local record = Moves.ByUnit[unit]
    if record == nil then
        return true
    end

    return Moves.Cancel(record.DomainId, unit)
end

local function IssueJobOrder(domain, job, unit, resolvedBpId)
    if unit == nil then
        return false
    end
    if JobByUnit[unit] ~= nil then
        return false
    end
    if not IsEngineFunction(IssueRepair) or not IsEngineFunction(IssueGuard)
        or not IsEngineFunction(IssueBuildMobile)
    then
        return false
    end

    -- v46: the engineer was on its way to the parking spot (or already waiting
    -- there). Our move is cleared first, so the job order is not queued behind a
    -- walk the engineer no longer needs. A move that cannot be cleared safely is
    -- left alone and the engineer stays untouched.
    if Moves.Has(unit) then
        if not Moves.Release(unit) then
            NoteReject("queue", unit, "could not clear the parking move")
            return false
        end
        JobsMetrics.ParkingPickups = (JobsMetrics.ParkingPickups or 0) + 1
    end

    -- Forced live re-read immediately before the order: the candidate scan ran
    -- from a pass memo, this is the atomic freshness check that protects
    -- player/AI orders issued while the scan was walking the army.
    local freeOk, freeReason = CheckFreeUnitState(unit, domain.Owner, true)
    if not freeOk then
        NoteReject(FreeRejectClass(freeReason), unit, freeReason)
        return false
    end

    local buildBpId = resolvedBpId or job.BlueprintId
    if job.Kind == "rebuild" and job.Target == false then
        if not buildBpId then
            return false
        end
        if not resolvedBpId then
            local resolved = ResolveBuildableBlueprint(unit, buildBpId)
            if not resolved then
                return false
            end
            buildBpId = resolved
        end
    end

    -- v53: never send a build order onto a cell that already carries a structure.
    -- The engine drops such an order without a word, the engineer walks home and
    -- the next pass repeats it - that is how one cell took 258 orders in
    -- game_28266541.log. Whatever stands there is taken as the target instead.
    if job.Kind == "rebuild" and job.Target == false and buildBpId then
        local occupant = Cascade.LiveStructureAtCell(domain, job.Pos)
        if occupant then
            job.Target = occupant
            job.AdoptedTick = JobsTickCounter
            job.FoundedProgress = false
            job.WorkStartedTick = false
            JobsDirty = true
            JobsMetrics.CellAdoptions = (JobsMetrics.CellAdoptions or 0) + 1
            if (job.OccupiedLogs or 0) < 3 then
                job.OccupiedLogs = (job.OccupiedLogs or 0) + 1
                LOG(string.format(
                    "Supreme Commander Domain E4: job %s found a structure already standing at (%.1f, %.1f) - no new order is sent, it is taken as the target (recorded %s, ordered %s)",
                    tostring(job.Key),
                    job.Pos[1],
                    job.Pos[3],
                    tostring(job.BlueprintId or "?"),
                    tostring(buildBpId)
                ))
            end
            return false
        end
    end

    local orderDispatched = false
    local ok, returnedToken = pcall(function()
        if job.Kind == "repair" and job.Target then
            orderDispatched = true
            return IssueRepair({ unit }, job.Target)
        elseif job.Kind == "rebuild" and job.Target then
            -- IssueRepair finishes incomplete structures in FA even when the
            -- original builder died (whereas IssueGuard on an orphaned
            -- foundation only stands guard next to it without building).
            orderDispatched = true
            return IssueRepair({ unit }, job.Target)
        elseif job.Target then
            -- Manual Staff assist anchor uses IssueGuard.
            orderDispatched = true
            return IssueGuard({ unit }, job.Target)
        elseif buildBpId then
            orderDispatched = true
            return IssueBuildMobile({ unit }, job.Pos, buildBpId, {})
        end

        return false
    end)

    if not ok or not orderDispatched or returnedToken == false then
        return false
    end

    -- v47: the ordered blueprint is below the one the rebuild asks for, so this
    -- is a cascade build: remember the request, the interim blueprint and start
    -- the upgrade phase as soon as the interim building is finished.
    if job.Kind == "rebuild" and job.Target == false and buildBpId
        and type(job.BlueprintId) == "string"
        and string.lower(buildBpId) ~= string.lower(job.BlueprintId)
        and BlueprintUpgradesFrom(job.BlueprintId, buildBpId)
    then
        job.TierUpBp = job.BlueprintId
        job.TierInterimBp = buildBpId
        job.TierOrderedBp = buildBpId
        JobsMetrics.CascadeBuilds = (JobsMetrics.CascadeBuilds or 0) + 1
        -- v53: bounded - a stuck cell repeated this line hundreds of times.
        if (job.CascadeBuildLogs or 0) < 3 then
            job.CascadeBuildLogs = (job.CascadeBuildLogs or 0) + 1
            LOG(string.format(
                "Supreme Commander Domain E4: job %s rebuilds %s as %s at (%.1f, %.1f) - the request stays open until %s stands there",
                tostring(job.Key),
                tostring(job.BlueprintId),
                tostring(buildBpId),
                job.Pos[1],
                job.Pos[3],
                tostring(job.BlueprintId)
            ))
        end
    end

    local trackedToken = ExtractIssuedOrderToken(unit, returnedToken)

    if buildBpId and job.Target == false then
        if job.OrderedBlueprintId ~= buildBpId and (JobsMetrics.BlueprintOrders or 0) < K.BlueprintOrderLogLimit then
            -- Provenance for the next log: "rebuilt T2 where a T1 stands" can
            -- only be answered if the ordered blueprint is written down.
            JobsMetrics.BlueprintOrders = (JobsMetrics.BlueprintOrders or 0) + 1
            LOG(string.format(
                "Supreme Commander Domain E4: job %s orders blueprint %s at (%.1f, %.1f) (recorded %s)",
                tostring(job.Key),
                tostring(buildBpId),
                job.Pos[1],
                job.Pos[3],
                tostring(job.BlueprintId or "unknown")
            ))
        end
        job.OrderedBlueprintId = buildBpId
        local key = PositionKey(job.Pos)
        local entry = ModBuildJournal[key]
        if entry == nil then
            RecordModBuild(domain, job.Pos, buildBpId)
            entry = ModBuildJournal[key]
        end
        if entry then
            entry.BlueprintId = buildBpId
            entry.State = "ordered"
            entry.Worker = unit
        end
    end

    job.Workers[unit] = {
        Token = trackedToken,
        IssuedTick = JobsTickCounter,
    }
    job.WorkerCount = job.WorkerCount + 1
    domain.JobWorkersCount = domain.JobWorkersCount + 1
    JobByUnit[unit] = job
    job.WorkStartedTick = false
    job.EverWorked = true
    if job.Kind == "rebuild" and job.Target == false and buildBpId then
        -- v53: safety valve against the request storm of game_28266541.log. A cell
        -- that swallowed dozens of orders (blocked ground, a structure the mod
        -- cannot see) is retried once every ten minutes instead of every pass, and
        -- says so once.
        job.BuildOrders = (job.BuildOrders or 0) + 1
        if job.BuildOrders > Cascade.FruitlessOrderCap then
            job.OrderBackoff = JobsTickCounter + Cascade.FruitlessBackoffScans
            if not job.OrderStormLogged then
                job.OrderStormLogged = true
                JobsMetrics.OrderStormBackoffs = (JobsMetrics.OrderStormBackoffs or 0) + 1
                LOG(string.format(
                    "Supreme Commander Domain E4: job %s has ordered %d builds at (%.1f, %.1f) and no building ever appeared - it now retries once every ten minutes instead of every pass",
                    tostring(job.Key),
                    job.BuildOrders,
                    job.Pos[1],
                    job.Pos[3]
                ))
            end
        end
    end
    MemoForgetFreeState(unit)
    -- [DESYNC-TRACE] the sim mutation itself: which unit, which target, which
    -- blueprint. Two clients that order different things differ here.
    Trace.Note(
        "order",
        unit,
        job.Target or job.Pos,
        tostring(job.Key) .. "/" .. tostring(buildBpId or job.Kind or "?")
    )
    JobsMetrics.Assigned = JobsMetrics.Assigned + 1
    JobsMetrics.OrdersIssued = JobsMetrics.OrdersIssued + 1
    JobsDirty = true
    if job.WorkerCount == 1 and (job.FirstWorkerLogs or 0) < 3 then
        job.FirstWorkerLogs = (job.FirstWorkerLogs or 0) + 1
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

NoteReject = function(class, unit, reason)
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

FreeRejectClass = function(reason)
    local text = type(reason) == "string" and reason or ""
    if string.find(text, "not idle", 1, true) then
        return "not_idle"
    end
    if string.find(text, "higher-tier", 1, true) then
        return "tier"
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

local function IsUnitAllowedForAutomaticJob(domain, unit)
    -- Manually assigned domain staff (including an explicitly staffed SACU)
    -- may work jobs in their own domain; unstaffed / auto candidates must be
    -- pure mobile field engineers (never ACU, SACU, Hive/Kennel or Pods).
    if domain.ExplicitMembers and domain.ExplicitMembers[unit] == true then
        return IsEngineerOrSubcommander(unit)
    end

    -- v64: an engineer the player pinned to another domain is never borrowed,
    -- not even while that domain is cold and has nothing for him to do.
    local homeId = EngineerDomainByUnit[unit]
    local home = homeId and Domains[homeId]
    if home and home.ExplicitMembers[unit] == true then
        return false
    end

    return IsPureFieldEngineer(unit)
end

local function GetCandidateMemberTier(domain, unit)
    local assignedDomainId = EngineerDomainByUnit[unit]
    if assignedDomainId == domain.Id then
        return 2
    end
    if assignedDomainId == nil then
        return 1
    end

    return 0
end

local function CollectJobCandidates(domain, job)
    local units = CollectAutoRecruitUnits(domain.Owner)
    if not units then
        return {}
    end

    local eligible = {}
    for _, unit in pairs(units) do
        if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            and JobByUnit[unit] == nil
            and domain.AutoExcluded[unit] == nil
            and IsUnitAllowedForAutomaticJob(domain, unit)
        then
            local freeOk, freeReason = CheckFreeUnitState(unit, domain.Owner)
            if not freeOk then
                NoteReject(FreeRejectClass(freeReason), unit, freeReason)
            else
                local capabilityOk, resolvedOrReason, upgradeHops = JobCapabilityOk(job, unit)
                if not capabilityOk then
                    NoteReject("capability", unit, resolvedOrReason)
                else
                    -- No navmesh query here: candidates are ordered by cheap
                    -- squared distance and only the ones about to be given
                    -- the order get path-checked in AssignJobWorker.
                    local pos = ReadUnitPosition(unit)
                    local dist = K.MaximumFiniteInput
                    if pos then
                        dist = DistanceSquared2D(pos, job.Pos)
                    end
                    local resolvedBp = (type(resolvedOrReason) == "string") and resolvedOrReason or false
                    table.insert(eligible, {
                        Unit = unit,
                        Position = pos or false,
                        Dist = dist,
                        MemberTier = GetCandidateMemberTier(domain, unit),
                        UpgradeHops = upgradeHops or 0,
                        ResolvedBp = resolvedBp,
                    })
                end
            end
        end
    end

    table.sort(eligible, function(a, b)
        if a.UpgradeHops ~= b.UpgradeHops then
            return a.UpgradeHops < b.UpgradeHops
        end
        if a.MemberTier ~= b.MemberTier then
            return a.MemberTier > b.MemberTier
        end
        if a.Dist ~= b.Dist then
            return a.Dist < b.Dist
        end

        -- [DESYNC-FIX Z1] Почему: tostring(unit) — процессо-зависимое значение (REPORT.md §4.2);
        -- tie-break по нему может дать разный порядок у клиентов. EntityId уникален
        -- у живой сущности; nil ставим после заданных с обеих сторон; равные id —
        -- один и тот же объект, взаимозаменяемы. См. REPORT.md §4.2.
        return CompareEntityOrder(a.Unit.EntityId, a.Position, b.Unit.EntityId, b.Position) < 0
    end)

    return eligible
end

local WorkerHasStartedJob

local function WorkerTokenMatchesSoleOrder(unit, workerRec)
    if type(workerRec) ~= "table" then
        return false
    end

    local token = workerRec.Token
    if token == nil or token == false then
        return false
    end

    local queue = Moves.ReadQueue(unit)
    if not queue or table.getn(queue) ~= 1 or type(queue[1]) ~= "table" then
        return false
    end

    if token == PendingQueueToken then
        return queue[1].commandType ~= K.MoveCommandType
    end

    return queue[1]._c_object == token
end

-- When a rebuild job has 0 workers and no free capable engineer is available
-- (e.g. every capable engineer is busy repairing chipped walls), preempt one
-- safely-tracked repair worker so structure restoration takes priority.
local function TryPreemptRepairWorkerForRebuild(domain, rebuildJob)
    if rebuildJob.Kind ~= "rebuild" or rebuildJob.WorkerCount > 0 then
        return false
    end
    if not IsEngineFunction(IssueClearCommands) then
        return false
    end

    local choices = {}
    for _, existing in pairs(DomainJobs(domain)) do
        if existing.Kind == "repair" and existing.WorkerCount > 0 then
            for unit, workerRec in pairs(existing.Workers) do
                if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
                    and not unit.PlatoonHandle
                    and not IsKnownAiManaged(unit, domain.Owner)
                    and WorkerTokenMatchesSoleOrder(unit, workerRec)
                then
                    local capOk, resolvedOrReason, upgradeHops = JobCapabilityOk(rebuildJob, unit)
                    if capOk then
                        local pathRead, canPath = pcall(function()
                            return unit:CanPathTo(rebuildJob.Pos)
                        end)
                        if pathRead and canPath ~= false then
                            local dist = 0
                            local posRead, pos = pcall(function()
                                return unit:GetPosition()
                            end)
                            if posRead and type(pos) == "table" then
                                dist = DistanceSquared2D(pos, rebuildJob.Pos)
                            end
                            local started = WorkerHasStartedJob(existing, unit) and 1 or 0
                            local isSolo = (existing.WorkerCount <= 1) and 1 or 0
                            table.insert(choices, {
                                Unit = unit,
                                RepairJob = existing,
                                Started = started,
                                IsSolo = isSolo,
                                UpgradeHops = upgradeHops or 0,
                                Dist = dist,
                                ResolvedBp = (type(resolvedOrReason) == "string") and resolvedOrReason or false,
                            })
                        end
                    end
                end
            end
        end
    end

    if table.getn(choices) == 0 then
        return false
    end

    table.sort(choices, function(a, b)
        if a.UpgradeHops ~= b.UpgradeHops then
            return a.UpgradeHops < b.UpgradeHops
        end
        if a.Started ~= b.Started then
            return a.Started < b.Started -- preempt travelling workers before active repairers
        end
        if a.IsSolo ~= b.IsSolo then
            return a.IsSolo < b.IsSolo -- preempt extra helpers before solo repairers
        end
        if a.Dist ~= b.Dist then
            return a.Dist < b.Dist
        end
        return (a.Unit.EntityId or 0) < (b.Unit.EntityId or 0)
    end)

    local pick = choices[1]
    ReleaseJobWorker(domain, pick.RepairJob, pick.Unit, false)
    if IssueJobOrder(domain, rebuildJob, pick.Unit, pick.ResolvedBp) then
        return true
    end

    return false
end

local function ArmyHasAnyCapableBuilderFor(domain, blueprintId)
    if not blueprintId then
        return true
    end

    local units = CollectAutoRecruitUnits(domain.Owner)
    if not units then
        return false
    end

    for _, unit in pairs(units) do
        if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            and domain.AutoExcluded[unit] == nil
            and IsUnitAllowedForAutomaticJob(domain, unit)
        then
            local resolved = ResolveBuildableBlueprint(unit, blueprintId)
            if resolved then
                return true
            end
        end
    end

    return false
end

local function AssignJobWorker(domain, job)
    local maxWorkers = GetMaxWorkersForJob(job)
    if job.WorkerCount >= maxWorkers then
        return false, "job worker cap reached"
    end

    local offerCap = GetDomainWorkerOfferCap(domain)
    if domain.JobWorkersCount < offerCap then
        local candidates = CollectJobCandidates(domain, job)
        local total = table.getn(candidates)
        if total > 0 then
            -- Probe the cheapest candidates first. The probe window restarts
            -- where the previous pass stopped, so a job whose nearby engineers
            -- are all cut off by terrain still walks the whole list over a few
            -- passes instead of paying for it in a single frame.
            local offset = job.PathProbeOffset or 0
            if offset >= total then
                offset = 0
            end
            local probes = 0
            local step = 0
            -- The window starts at PathProbeOffset, so the walk must stop at the
            -- end of the list instead of counting to `total` from `offset`
            -- (v18 read candidates[total + 1] here).
            while probes < K.MaxPathProbesPerJob and offset + step < total do
                local index = offset + step + 1
                step = step + 1
                local entry = candidates[index]
                if entry and entry.Unit then
                    probes = probes + 1
                    if CanUnitPathTo(entry.Unit, job.Pos) then
                        if IssueJobOrder(domain, job, entry.Unit, entry.ResolvedBp) then
                            job.NoCapableBuilder = false
                            job.PathProbeOffset = 0
                            return true
                        end
                    else
                        NoteReject("no_path", entry.Unit, "cannot path to job target")
                    end
                else
                    -- A hole ends the window: nothing after it can be valid.
                    step = total
                end
            end
            job.PathProbeOffset = offset + probes
            if job.PathProbeOffset >= total then
                job.PathProbeOffset = 0
            end
        end
    end

    if job.Kind == "rebuild" and job.WorkerCount == 0 then
        if TryPreemptRepairWorkerForRebuild(domain, job) then
            job.NoCapableBuilder = false
            return true
        end
        if job.Target == false and job.BlueprintId then
            job.NoCapableBuilder = not ArmyHasAnyCapableBuilderFor(domain, job.BlueprintId)
        else
            job.NoCapableBuilder = false
        end
    end

    if domain.JobWorkersCount >= offerCap then
        return false, "domain job worker cap reached"
    end

    return false, "no free engineer candidates"
end

local function ClearOwnedToken(unit, workerRec)
    local token = type(workerRec) == "table" and workerRec.Token or workerRec
    if token == nil or token == false then
        return
    end

    local queue = Moves.ReadQueue(unit)
    if not queue then
        return
    end

    local queueCount = table.getn(queue)
    if queueCount == 0 then
        return
    end

    if token == PendingQueueToken then
        if queueCount == 1
            and type(queue[1]) == "table"
            and queue[1].commandType ~= K.MoveCommandType
        then
            if pcall(IssueClearCommands, { unit }) then
                Trace.Note("clear", unit, false, "job-order")
            end
        end
        return
    end

    local found = false
    for index = 1, queueCount do
        if type(queue[index]) == "table" and queue[index]._c_object == token then
            found = true
            break
        end
    end

    if not found then
        return
    end

    if queueCount == 1 then
        if pcall(IssueClearCommands, { unit }) then
            Trace.Note("clear", unit, false, "job-order")
        end
    else
        -- Never wipe foreign orders (same safety rule as Moves.Cancel).
        WARN(string.format(
            "Supreme Commander Domain E4: preserved unit %s queue because the job command is not its sole command",
            tostring(unit.EntityId or "unknown")
        ))
    end
end

ReleaseJobWorker = function(domain, job, unit, moveHome)
    local workerRec = job.Workers[unit]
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

    ClearOwnedToken(unit, workerRec)

    if moveHome and JobCompletionPolicy == "centre" then
        local homeDomainId = EngineerDomainByUnit[unit] or domain.Id
        if not Domains[homeDomainId] then
            homeDomainId = domain.Id
        end
        table.insert(PendingHomeMoves, {
            Unit = unit,
            DomainId = homeDomainId,
            Attempts = 0,
        })
    end
end

--- v64: a manual assignment overrides whatever the engineer does for another
--- domain: that job releases him (only its own order is cleared). Global, because
--- AssignSelected is defined above the job engine.
function LeaveJobsElsewhere(unit, domain)
    for index = table.getn(PendingHomeMoves), 1, -1 do
        if PendingHomeMoves[index].Unit == unit then
            table.remove(PendingHomeMoves, index)
        end
    end

    local job = JobByUnit[unit]
    if job == nil then
        return
    end
    JobsDirty = true    -- a helper may be joining the roster
    for _, other in pairs(Domains) do
        if other ~= domain and DomainJobs(other)[job.Key] == job then
            ReleaseJobWorker(other, job, unit, false)
            MemoForgetFreeState(unit)
            return
        end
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
        if not closed and not job.AdoptedUnfinished then
            -- A destroyed building was successfully reconstructed: reset the
            -- 1-minute rebuild-drought timer.
            domain.RebuildDroughtStartTick = JobsTickCounter
        end

        local finished = false
        if not closed then
            -- v55: whichever path closes the request, the building that took the
            -- cell inherits what the lost one was told to do - production queue
            -- (E6), rally point and standing orders, assisting engineers. Every
            -- restore consumes its entry, so a path that already restored is a
            -- no-op here.
            finished = job.Target
            if finished == false or finished == nil then
                finished = Cascade.LiveStructureAtCell(domain, job.Pos)
            end
            if finished then
                Approval.RestoreQueue(domain, job, finished)
                Approval.RestoreOrders(domain, job, finished)
                Approval.RestoreAssists(domain, job, finished)
            end
        end

        local event = "released"
        if finished then
            event = "restored"
        elseif reason == "owner demolition" or reason == "upgrade cancelled by the player" then
            event = "cancelled"
        end
        Approval.BridgeClose(domain, job, event, finished or nil)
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

-- True only when `unit` has actually begun repairing/building `job` (never
-- merely assigned or still driving to the building).
WorkerHasStartedJob = function(job, unit)
    local ok, started = pcall(function()
        if not IsEntity(unit) or unit.Dead then
            return false
        end

        if IsEngineFunction(unit.IsUnitState) and unit:IsUnitState("Moving") then
            return false
        end

        local target = job.Target
        -- 1) FAF Unit.lua OnStartRepair sets target.Repairers[eng.EntityId] = eng
        --    when the repair beam actually engages (and clears on OnStopRepair).
        if target and type(target) == "table" and type(target.Repairers) == "table" then
            if unit.EntityId ~= nil and target.Repairers[unit.EntityId] == unit then
                return true
            end
        end

        local isRepairing = IsEngineFunction(unit.IsUnitState) and unit:IsUnitState("Repairing")
        local isBuilding = IsEngineFunction(unit.IsUnitState) and unit:IsUnitState("Building")

        -- 2) Engine focus unit + active Repairing/Building state.
        if IsEngineFunction(unit.GetFocusUnit) then
            local focus = unit:GetFocusUnit()
            if target then
                return focus == target and (isRepairing or isBuilding)
            end
            return false
        end

        if isRepairing or isBuilding then
            return job.Kind ~= "rebuild" or target ~= false
        end

        -- 3) Minimal unit-test harness fallback (only when neither GetFocusUnit
        --    nor target.Repairers exists in the environment).
        if target and type(target) == "table" and type(target.Repairers) == "table" then
            return false
        end
        if job.Kind == "rebuild" and target == false then
            return false
        end

        local pos = unit:GetPosition()
        if type(pos) ~= "table"
            or not IsFiniteNumber(pos[1]) or not IsFiniteNumber(pos[3])
        then
            return false
        end
        return DistanceSquared2D(pos, job.Pos) <= K.WorkerArriveRadiusSq
    end)

    return ok and started == true
end

local function AllWorkersStartedJob(job)
    if job.WorkerCount <= 0 then
        return false
    end

    local anyChecked = false
    for unit in pairs(job.Workers) do
        anyChecked = true
        if not WorkerHasStartedJob(job, unit) then
            return false
        end
    end

    return anyChecked
end

local function DomainHasRebuildNeedingWorkers(domain)
    for _, existing in pairs(DomainJobs(domain)) do
        if existing.Kind == "rebuild" and existing.WorkerCount == 0
            and not existing.NoCapableBuilder
        then
            return true
        end
    end
    return false
end

local function RotateBlockedRebuildToBacklog(domain, blockedJob)
    if blockedJob.Kind ~= "rebuild" or blockedJob.Target ~= false
        or blockedJob.WorkerCount > 0 or not blockedJob.NoCapableBuilder
    then
        return false
    end

    local pending = DomainPendingRebuilds(domain)
    local pCount = table.getn(pending)
    if pCount == 0 then
        return false
    end

    local promoteIndex = false
    for index = 1, pCount do
        local item = pending[index]
        if ArmyHasAnyCapableBuilderFor(domain, item.BlueprintId) then
            promoteIndex = index
            break
        end
    end
    if not promoteIndex then
        return false
    end

    local promotedItem = table.remove(pending, promoteIndex)
    local jobs = DomainJobs(domain)
    jobs[blockedJob.Key] = nil
    ForgetModBuild(blockedJob.Pos)
    Approval.BridgeClose(domain, blockedJob, "released")

    table.insert(pending, {
        Key = blockedJob.Key,
        Pos = { blockedJob.Pos[1], blockedJob.Pos[2], blockedJob.Pos[3] },
        BlueprintId = blockedJob.BlueprintId,
        AlreadyCounted = true,
    })

    local replacement = CreateJob(
        domain,
        promotedItem.Key,
        "rebuild",
        promotedItem.Pos,
        promotedItem.BlueprintId,
        false,
        false
    )
    if replacement then
        if promotedItem.AlreadyCounted and JobsMetrics.RebuildCreated > 0 then
            JobsMetrics.RebuildCreated = JobsMetrics.RebuildCreated - 1
        end
        RecordModBuild(domain, promotedItem.Pos, promotedItem.BlueprintId)
        AssignJobWorker(domain, replacement)
        return true
    end

    return false
end

local function PruneJobWorkers(domain, job)
    local dropDead = {}
    local dropDetached = {}

    for unit, workerRec in pairs(job.Workers) do
        local aliveRead, alive = pcall(function()
            return IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
        end)
        if not aliveRead or not alive then
            table.insert(dropDead, unit)
        elseif type(workerRec) == "table" and JobsTickCounter > workerRec.IssuedTick then
            local queue = Moves.ReadQueue(unit)
            if queue then
                local qCount = table.getn(queue)
                -- Bind deferred IssueBuildMobile token once the 3-tick engine
                -- delay has populated queue[1]._c_object.
                if workerRec.Token == PendingQueueToken
                    and qCount == 1
                    and type(queue[1]) == "table"
                    and queue[1]._c_object ~= nil
                    and queue[1].commandType ~= K.MoveCommandType
                then
                    workerRec.Token = queue[1]._c_object
                end

                local isBusyWork = IsEngineFunction(unit.IsUnitState)
                    and (unit:IsUnitState("Building")
                        or unit:IsUnitState("Repairing")
                        or unit:IsUnitState("Guarding"))

                if qCount == 0
                    and (not IsEngineFunction(unit.IsIdleState) or unit:IsIdleState())
                    and not isBusyWork
                then
                    -- Order aborted/blocked (e.g. blocked build footprint or
                    -- player pressed Stop): free the slot so the job can retry.
                    table.insert(dropDetached, unit)
                elseif workerRec.Token ~= PendingQueueToken
                    and workerRec.Token ~= nil
                    and qCount > 0
                then
                    local stillPresent = false
                    for index = 1, qCount do
                        if type(queue[index]) == "table"
                            and queue[index]._c_object == workerRec.Token
                        then
                            stillPresent = true
                            break
                        end
                    end
                    if not stillPresent then
                        -- Player replaced the unit's queue manually: detach
                        -- without clearing or touching the player's new order.
                        table.insert(dropDetached, unit)
                    end
                end
            end
        end
    end

    for index = 1, table.getn(dropDead) do
        local unit = dropDead[index]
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

    for index = 1, table.getn(dropDetached) do
        local unit = dropDetached[index]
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

--- v47: can anybody in this army build `blueprintId`? Asked once per pass and
--- owner: the answer decides whether a rebuild waits for a better engineer or
--- goes straight to the tier it can get.
function Cascade.ArmyCanBuild(owner, blueprintId)
    local cache = Memo ~= false and Memo.ArmyCanBuild or false
    local perOwner = cache and cache[owner] or false
    if perOwner and perOwner[blueprintId] ~= nil then
        return perOwner[blueprintId]
    end

    local capable = false
    local units = CollectAutoRecruitUnits(owner)
    if units then
        for _, unit in pairs(units) do
            if IsEntity(unit) and not unit.Dead
                and CanEngineerBuildBlueprint(unit, blueprintId)
            then
                capable = true
                break
            end
        end
    end

    if cache then
        if perOwner == false then
            perOwner = {}
            cache[owner] = perOwner
        end
        perOwner[blueprintId] = capable
    end

    return capable
end

--- v47: is `blueprintId` the building the request really means? The engine swaps
--- the unit's blueprint in place on an upgrade, so "the asked-for building stands
--- here" is a blueprint id comparison.
--- v47: the blueprint `blueprintId` is upgraded in place from, or false when it
--- stands on its own. Upgrade chains are one-directional blueprint data, so this
--- is the only place that knows how to read them.
--- v59: the faction a blueprint declares, read from the blueprint itself (never
--- from a unit id prefix, which would tie the mod to vanilla naming).
function Cascade.BlueprintFaction(blueprintId)
    if type(blueprintId) ~= "string" then
        return false
    end

    local bp = LookupBlueprintTable(blueprintId)
    local general = bp and bp.General
    local name = general and (general.FactionName or general.Faction)
    if type(name) ~= "string" or string.len(name) == 0 then
        return false
    end
    return name
end

--- v62: can this blueprint be put on an empty cell by an engineer? A base of a
--- chain always can; a higher rung only when the blueprint declares a builder
--- category. Whether this particular engineer (and army - HQ restrictions) may
--- do it is still the engine's answer (`Unit:CanBuild`).
function Cascade.Placeable(blueprintId)
    if not Cascade.ParentBp(blueprintId) then
        return true
    end

    local bp = LookupBlueprintTable(blueprintId)
    local list = bp and bp.Categories
    if type(list) ~= "table" then
        return false
    end
    for _, name in pairs(list) do
        if type(name) == "string" and string.find(name, "^BUILTBY")
            and (string.find(name, "ENGINEER$") or string.find(name, "COMMANDER$"))
        then
            return true
        end
    end
    return false
end

function Cascade.HasCategory(blueprintId, wanted)
    local bp = LookupBlueprintTable(blueprintId)
    local list = bp and bp.Categories
    if type(list) ~= "table" then
        return false
    end
    for _, name in pairs(list) do
        if name == wanted then
            return true
        end
    end
    return false
end

--- v62: is `blueprintId` a legal step towards `requestedBp` - either part of the
--- chain the request comes from, or a building whose forward pointer leads there.
--- An HQ factory and a support factory share only the T1 base.
function Cascade.LeadsTo(blueprintId, requestedBp)
    return Cascade.IsRequested(blueprintId, requestedBp)
        or BlueprintUpgradesFrom(requestedBp, blueprintId)
        or Cascade.ReachesBp(blueprintId, requestedBp)
end

--- v62: the factory on the cell took the other branch (HQ instead of support or
--- the reverse). No upgrade order can bring it back.
function Cascade.WrongVariant(currentBp, requestedBp)
    if type(currentBp) ~= "string" or type(requestedBp) ~= "string" then
        return false
    end
    return (Cascade.HasCategory(currentBp, "FACTORY") or Cascade.ParentBp(currentBp) ~= false)
        and Cascade.HasCategory(requestedBp, "FACTORY")
        and not Cascade.LeadsTo(currentBp, requestedBp)
end

--- v62: is the structure still working on something (upgrading, producing, or
--- holding the upgrade in its queue)? Then an ordered upgrade is not yet refused.
function Cascade.UpgradeRunning(unit, targetBp)
    if unit == nil then
        return false
    end

    local ok, running = pcall(function()
        if unit.UnitBeingBuilt ~= nil and not unit.UnitBeingBuilt.Dead then
            return true
        end
        if IsEngineFunction(unit.IsUnitState) and unit:IsUnitState("Upgrading") then
            return true
        end
        for _, command in pairs(unit:GetCommandQueue() or {}) do
            local blueprintId = command.blueprintId or command.BlueprintId
            if type(blueprintId) == "string" and type(targetBp) == "string"
                and string.lower(blueprintId) == string.lower(targetBp)
            then
                return true
            end
        end
        return false
    end)
    return ok and running == true
end

--- v63: is the upgrade to `targetBp` actually under construction? Production of
--- an ordinary unit does not count, a paused upgrade does.
function Cascade.IsUpgrading(unit, targetBp)
    local ok, running = pcall(function()
        local built = unit.UnitBeingBuilt
        if built ~= nil and not built.Dead then
            local id = built.UnitId or (built.Blueprint and built.Blueprint.BlueprintId)
            if type(id) == "string" and string.lower(id) == string.lower(targetBp) then
                return true
            end
        end
        return IsEngineFunction(unit.IsUnitState) and unit:IsUnitState("Upgrading")
    end)
    return ok and running == true
end

function Cascade.IsQueued(unit, targetBp)
    local ok, queued = pcall(function()
        for _, command in pairs(unit:GetCommandQueue() or {}) do
            local id = command.blueprintId or command.BlueprintId
            if type(id) == "string" and string.lower(id) == string.lower(targetBp) then
                return true
            end
        end
        return false
    end)
    return ok and queued == true
end

--- v63: a pass sees a job every 5 s, so an upgrade the player stopped sooner
--- looked like the engine's refusal. Runs every slice (0.5 s) and only notes that
--- the ordered upgrade did start; Cascade.UpgradeState decides what it means.
--- Engine reads happen only for a job whose order has not been seen running yet.
function Cascade.WatchUpgrades()
    for _, domain in pairs(Domains) do
        for _, job in pairs(DomainJobs(domain)) do
            local awaited, unit = job.TierAwaitingBp, job.Target
            local running = job.TierRunning
            if awaited and unit
                and not (running and running.Unit == unit and running.Bp == awaited)
                and IsEntity(unit) and not unit.Dead
                and Cascade.IsUpgrading(unit, awaited)
            then
                job.TierRunning = { Unit = unit, Bp = awaited, From = job.TierAwaitingFrom, Idle = 0 }
            end
        end
    end
end

--- false: nothing to report; "wait": the upgrade just stopped; "cancelled": it
--- ran, and the same building has stood without it for two passes. An upgrade
--- that never started is the engine's refusal and keeps the old handling.
function Cascade.UpgradeState(job, rec)
    local awaited = job.TierAwaitingBp
    if awaited and Cascade.IsUpgrading(rec.Unit, awaited) then
        job.TierRunning = { Unit = rec.Unit, Bp = awaited, From = rec.Bp, Idle = 0 }
        return false
    end

    local running = job.TierRunning
    if not running then
        return false
    end
    if running.Unit ~= rec.Unit or running.From ~= rec.Bp then
        job.TierRunning = false
        return false
    end
    if Cascade.IsUpgrading(rec.Unit, running.Bp) or Cascade.IsQueued(rec.Unit, running.Bp) then
        running.Idle = 0
        return false
    end

    running.Idle = running.Idle + 1
    if running.Idle >= 2 then
        return "cancelled"
    end
    return "wait"
end

function Cascade.ParentBp(blueprintId)
    if type(blueprintId) ~= "string" then
        return false
    end

    local bp = LookupBlueprintTable(blueprintId)
    local general = bp and bp.General
    local parent = general and (general.UpgradesFrom or general.UpgradesFromBase)
    -- FAF's T1 factories name themselves as UpgradesFromBase.
    if type(parent) ~= "string" or string.len(parent) == 0 or parent == "none"
        or string.lower(parent) == string.lower(blueprintId)
    then
        return false
    end

    return parent
end

--- v47: the blueprint the engine will accept for an in-place upgrade that moves
--- `currentBp` one step towards `requestedBp`. Upgrades go one step at a time - a
--- T1 HQ cannot be turned into a T3 HQ by a single order - and a support factory
--- has no upgrade chain at all, so `false` here means "this cell can only be built
--- from scratch".
function Cascade.NextStep(currentBp, requestedBp)
    if type(currentBp) ~= "string" or type(requestedBp) ~= "string" then
        return false
    end
    if string.lower(currentBp) == string.lower(requestedBp) then
        return requestedBp
    end

    local levelBp = requestedBp
    local visited = {}
    for _ = 1, 12 do
        visited[levelBp] = true
        local parent = Cascade.ParentBp(levelBp)
        if not parent or visited[parent] then
            return false
        end
        if string.lower(parent) == string.lower(currentBp) then
            return levelBp
        end
        levelBp = parent
    end

    return false
end

--- v56: FAF's forward pointer of an upgrade chain - the blueprint this one
--- becomes. A mex chain has no step-wise UpgradesFrom (T2 and T3 both point at the
--- base), so the forward pointer is the only data that names the next tier.
function Cascade.UpgradesToBp(blueprintId)
    if type(blueprintId) ~= "string" then
        return false
    end

    local bp = LookupBlueprintTable(blueprintId)
    local general = bp and bp.General
    local upTo = general and (general.UpgradesTo or general.UpgradesToBase)
    if type(upTo) ~= "string" or string.len(upTo) == 0 or upTo == "none" then
        return false
    end
    if string.lower(upTo) == string.lower(blueprintId) then
        return false
    end
    return upTo
end

--- v56: does the forward chain of `fromBp` reach `targetBp`? Used so a forward
--- pointer is never followed away from what the domain actually lost.
function Cascade.ReachesBp(fromBp, targetBp)
    local levelBp = fromBp
    local visited = {}
    for _ = 1, 12 do
        if string.lower(levelBp) == string.lower(targetBp) then
            return true
        end
        if visited[levelBp] then
            return false
        end
        visited[levelBp] = true

        local nextBp = Cascade.UpgradesToBp(levelBp)
        if not nextBp then
            return false
        end
        levelBp = nextBp
    end

    return false
end

--- v56: every rung between the building that stands here and what the request
--- asks for, nearest first.
---
--- `NextStep` answers this for a step-wise chain, but a mex chain is not
--- step-wise in the blueprint data: T2 and T3 point at the *base* through
--- `General.UpgradesFromBase`, so "the next rung" reads as T3 and the engine
--- silently ignores an upgrade that skips a tier. Listing the candidates lets the
--- engine pick: `ChooseRung` asks `Unit:CanBuild` about each one.
function Cascade.RungCandidates(currentBp, requestedBp)
    if type(currentBp) ~= "string" or type(requestedBp) ~= "string" then
        return {}
    end

    local chain, visited = {}, {}
    local levelBp = requestedBp
    for _ = 1, 12 do
        if visited[levelBp] then
            break
        end
        visited[levelBp] = true
        if string.lower(levelBp) ~= string.lower(currentBp) then
            table.insert(chain, levelBp)
        end

        local parent = Cascade.ParentBp(levelBp)
        if not parent or string.lower(parent) == string.lower(currentBp) then
            break
        end
        levelBp = parent
    end

    -- chain was collected from the request downwards; nearest first is the
    -- reverse of that.
    local candidates = {}
    if Cascade.WrongVariant(currentBp, requestedBp) then
        return candidates
    end
    for index = table.getn(chain), 1, -1 do
        if not BlueprintUpgradesFrom(currentBp, chain[index]) then
            table.insert(candidates, chain[index])
        end
    end
    return candidates
end

--- v56: which rung to order, and why. `Unit:CanBuild` is not used as a veto any
--- more (v53 learned that upgrade-only blueprints make it say no to legal rungs) -
--- it is used to *choose*: the first candidate the engine says yes to wins, then
--- the nearest one the job has not tried yet.
function Cascade.ChooseRung(structure, currentBp, requestedBp, tried)
    local chain = Cascade.RungCandidates(currentBp, requestedBp)

    -- The forward pointer of the chain ("this blueprint becomes that one"). It is
    -- the only data naming the next tier of a mex chain, so it is a candidate -
    -- but only a step the chain really takes from here, and only after every rung
    -- the chain itself offers.
    -- v62: a T1 factory points forward at its HQ, so the pointer is followed only
    -- when it leads to what the domain lost.
    local forward = Cascade.UpgradesToBp(currentBp)
    if forward and Cascade.HasCategory(requestedBp, "FACTORY")
        and not Cascade.LeadsTo(forward, requestedBp)
    then
        forward = false
    end
    if forward then
        local parent = Cascade.ParentBp(forward)
        if not parent or string.lower(parent) ~= string.lower(currentBp) then
            forward = false
        elseif string.lower(forward) == string.lower(requestedBp) then
            forward = false               -- already a chain candidate
        end
    end

    local function untried(candidate)
        return not (tried and tried[candidate])
    end

    -- The engine is the oracle: the first rung it says yes to wins. This is how a
    -- mex climbs one tier at a time even when the chain data only knows the base.
    if IsEngineFunction(structure and structure.CanBuild) then
        for index = 1, table.getn(chain) do
            local candidate = chain[index]
            if untried(candidate) then
                local ok, canBuild = pcall(function()
                    return structure:CanBuild(candidate)
                end)
                if ok and canBuild then
                    return candidate, "engine"
                end
            end
        end
        if forward and untried(forward) then
            local ok, canBuild = pcall(function()
                return structure:CanBuild(forward)
            end)
            if ok and canBuild then
                return forward, "engine-forward"
            end
        end
    end

    -- Nothing the engine would confirm: the nearest rung not tried yet, then the
    -- forward pointer as the last resort.
    for index = 1, table.getn(chain) do
        local candidate = chain[index]
        if untried(candidate) then
            return candidate, "chain"
        end
    end
    if forward and untried(forward) then
        return forward, "forward"
    end

    return false, false
end

--- v47: is the player producing from this factory right now? An upgrade order
--- drops whatever the factory was building, so the cascade waits for it to fall
--- idle instead of wiping the player's queue.
function Cascade.FactoryBusy(rec, upgradeBp)
    local unit = rec and rec.Unit
    if unit == nil then
        return false
    end

    local ok, beingBuilt = pcall(function()
        return unit.UnitBeingBuilt
    end)
    if ok and beingBuilt ~= nil then
        return true
    end

    local queueOk, queue = pcall(function()
        return unit:GetCommandQueue()
    end)
    if not queueOk or type(queue) ~= "table" then
        return false
    end

    -- v53: our own upgrade order sits in the queue of the building being upgraded,
    -- so a plain "queue is not empty" made the mod announce production that did not
    -- exist and hold the next rung for a minute at a time.
    for index = 1, table.getn(queue) do
        local command = queue[index]
        if type(command) ~= "table" then
            return true
        end

        -- v63: Guard, Patrol and the like carry no blueprint - not production.
        local blueprintId = command.blueprintId or command.BlueprintId
        if type(blueprintId) == "string"
            and (upgradeBp == nil or string.lower(blueprintId) ~= string.lower(upgradeBp))
        then
            return true
        end
    end

    return false
end

--- v53: does a live structure of this domain's army stand on the cell right now?
--- A field log (game_28266541.log) had one cell take 258 build orders: the interim
--- building was upgraded, an upgrade replaces the unit, the job's target died with
--- it, and the rebuilt order was sent onto a cell that was already occupied - the
--- engine ignores such an order silently, the engineer walks back, and the loop
--- repeated for the whole match. The cell is the answer, the entity is not.
--- v59: optionally `requestedBp` limits the answer to a unit that is on the chain
--- of the request. An in-place upgrade replaces the unit, so the cell is adopted -
--- but a *mobile* unit that happens to stand there is not the next rung of
--- anything: game_28266928.log ordered a Cybran engineer to become a Seraphim
--- structure six times before giving up.
function Cascade.LiveStructureAtCell(domain, position, requestedBp)
    if type(position) ~= "table" then
        return false
    end

    local structures = CollectOwnerStructures(domain.Owner)
    if structures == false or structures == nil then
        return false
    end

    local key = PositionKey(position)
    for index = 1, table.getn(structures) do
        local entry = structures[index]
        if entry.Pos ~= nil and PositionKey(entry.Pos) == key then
            local unit = entry.Unit
            local ok, alive = pcall(function()
                return IsEntity(unit) and not unit.Dead
            end)
            if ok and alive then
                local isStructure = UnitHasCategoryFlag(unit, categories and categories.STRUCTURE, "STRUCTURE")
                if isStructure and type(requestedBp) == "string" then
                    local bpOk, blueprint = pcall(function()
                        return unit:GetBlueprint()
                    end)
                    local unitBp = bpOk and type(blueprint) == "table" and blueprint.BlueprintId or false
                    if type(unitBp) ~= "string" or (
                        not Cascade.IsRequested(unitBp, requestedBp)
                        and not BlueprintUpgradesFrom(unitBp, requestedBp)
                        and not BlueprintUpgradesFrom(requestedBp, unitBp)
                    ) then
                        -- Not on the chain of what the domain lost: leave the cell
                        -- to the normal rebuild path.
                        return false
                    end
                elseif not isStructure then
                    return false
                end

                return unit
            end
        end
    end

    return false
end

function Cascade.IsRequested(blueprintId, expectedBp)
    if type(blueprintId) ~= "string" or type(expectedBp) ~= "string" then
        return false
    end

    return string.lower(blueprintId) == string.lower(expectedBp)
end

--- v52: orders the in-place upgrade on the STRUCTURE itself. There is no
--- engineer to look for: FA engineers never carry an upgrade blueprint in their
--- build menu, so "an engineer that can build the next tier" described nobody.
--- The old code therefore ordered nothing at all - game_28266423.log has 265
--- rebuild jobs, many "put uebX at …; waiting to upgrade it to uebY" lines and
--- not a single "orders the upgrade". `IssueUpgrade` is the Sim half of the UI's
--- UNITCOMMAND_Upgrade (see engine/Sim.lua): the structure builds itself up,
--- exactly like the Upgrade button in the panel.
function Cascade.OrderUpgrade(domain, job, stepBp, structure, fromBp)
    local target = stepBp or job.TierUpBp
    if structure == nil or type(target) ~= "string" then
        return false
    end
    if not IsEngineFunction(IssueUpgrade) then
        return false
    end

    -- v53/v55: the engine must agree that this building may become the next rung,
    -- but its build menu is not the only legal answer - upgrade-only blueprints
    -- (mexes, radars, shields) are refused by CanBuild even when the chain is
    -- exactly right. See Cascade.UpgradeAllowed.
    local techOk, techReason = Cascade.UpgradeAllowed(structure, fromBp or job.TierStepFrom, target)
    if not techOk then
        job.TierTechWaits = (job.TierTechWaits or 0) + 1
        job.TierUpRetryTick = JobsTickCounter + Cascade.UpgradeRetryScans
        JobsMetrics.CascadeTechWaits = (JobsMetrics.CascadeTechWaits or 0) + 1
        JobsDirty = true
        if (job.TierTechLogs or 0) < 2 then
            job.TierTechLogs = (job.TierTechLogs or 0) + 1
            LOG(string.format(
                "Supreme Commander Domain E4: job %s holds the upgrade %s -> %s at (%.1f, %.1f) - the engine says this building may not become it yet (wait %d)",
                tostring(job.Key),
                tostring(fromBp or job.TierStepFrom or "?"),
                target,
                job.Pos[1],
                job.Pos[3],
                job.TierTechWaits
            ))
            if (job.TierTechLogs or 0) == 1 then
                LOG(string.format(
                    "Supreme Commander Domain E4: job %s may not upgrade to %s yet (%s)",
                    tostring(job.Key),
                    tostring(target),
                    tostring(techReason)
                ))
            end
        end
        return false
    end

    job.TierUpAttempts = (job.TierUpAttempts or 0) + 1
    job.TierUpRetryTick = JobsTickCounter + Cascade.UpgradeRetryScans

    local ok, failure = pcall(IssueUpgrade, { structure }, target)
    if not ok then
        JobsMetrics.CascadeUpgradeErrors = (JobsMetrics.CascadeUpgradeErrors or 0) + 1
        if (JobsMetrics.CascadeUpgradeErrorLogs or 0) < 5 then
            JobsMetrics.CascadeUpgradeErrorLogs = (JobsMetrics.CascadeUpgradeErrorLogs or 0) + 1
            LOG(string.format(
                "Supreme Commander Domain E4: the engine refused the upgrade order %s -> %s at (%.1f, %.1f): %s (attempt %d of %d)",
                tostring(fromBp or job.TierStepFrom or "?"),
                target,
                job.Pos[1],
                job.Pos[3],
                tostring(failure),
                job.TierUpAttempts,
                Cascade.UpgradeAttempts
            ))
        end
        return false
    end

    if fromBp then
        job.TierStepFrom = fromBp
    end

    -- v56: remember what was asked for, so the next passes can see whether the
    -- engine actually took it. A refused upgrade throws nothing - it is simply
    -- ignored - and a mex that was asked to skip a tier looked exactly like a
    -- building nobody had ordered anything for.
    job.TierAwaitingBp = target
    Trace.Note("upgrade", structure, job.Pos, target)
    job.TierAwaitingFrom = fromBp or job.TierStepFrom
    job.TierAwaitingTick = JobsTickCounter

    JobsMetrics.CascadeUpgrades = (JobsMetrics.CascadeUpgrades or 0) + 1
    JobsDirty = true
    LOG(string.format(
        "Supreme Commander Domain E4: job %s orders the upgrade %s -> %s (asking for %s) at (%.1f, %.1f) (attempt %d, the structure builds itself up)",
        tostring(job.Key),
        tostring(job.TierStepFrom or "?"),
        target,
        tostring(job.TierUpBp),
        job.Pos[1],
        job.Pos[3],
        job.TierUpAttempts
    ))
    return true
end

--- v55: is an in-place upgrade of this very structure to `target` legal?
---
--- The v53 gate asked `structure:CanBuild(target)` and treated "no" as "wait for
--- tech". game_2826667x.log showed the price: a mass extractor, a radar and a
--- shield are *upgrade-only* blueprints - they never appear in an engineer's build
--- menu, so CanBuild answers no to every one of them, and the T3 mex the player had
--- built stayed a T1 forever. Three answers are legal, in this order:
---   1. the blueprint chain: the target is upgraded from the building that stands
---      here (`General.UpgradesFrom`), which no other faction's blueprint can be;
---   2. the engine's own next-upgrade hint (`Unit.UpgradesTo`);
---   3. the engine's build menu (support factories and other directly buildable
---      rungs, where CanBuild is true and the chain does not apply).
function Cascade.UpgradeAllowed(structure, fromBp, target)
    local currentBp = fromBp
    if type(currentBp) ~= "string" then
        local bpOk, blueprint = pcall(function()
            return structure:GetBlueprint()
        end)
        if bpOk and type(blueprint) == "table" then
            currentBp = blueprint.BlueprintId
        end
    end
    if type(currentBp) ~= "string" then
        return false, "unknown"
    end
    if string.lower(currentBp) == string.lower(target) then
        return false, "already"
    end

    -- v62: a support factory is restricted until the army owns the matching HQ.
    -- The chain says "legal", the engine would drop the order silently and the
    -- rung would be written off - so wait for the HQ instead.
    if Cascade.HasCategory(target, "SUPPORTFACTORY")
        and IsEngineFunction(structure and structure.CanBuild)
    then
        local ok, canBuild = pcall(function()
            return structure:CanBuild(target)
        end)
        if ok and not canBuild then
            return false, "headquarters"
        end
    end

    -- v59: an upgrade never crosses a faction. game_28266928.log had a Cybran
    -- record asked to become a Seraphim blueprint (urb0102 -> zrb9502) and the
    -- engine refused it six times; the pair came from a mobile unit adopted onto
    -- the cell. A faction change is not an in-place upgrade, whatever the chain
    -- of a modded blueprint set says.
    local currentFaction = Cascade.BlueprintFaction(currentBp)
    local targetFaction = Cascade.BlueprintFaction(target)
    if currentFaction and targetFaction
        and string.lower(currentFaction) ~= string.lower(targetFaction)
    then
        return false, "faction"
    end

    local parent = Cascade.ParentBp(target)
    if parent and string.lower(parent) == string.lower(currentBp) then
        return true, "chain"
    end

    local hintOk, upgradesTo = pcall(function()
        return structure.UpgradesTo
    end)
    if hintOk and type(upgradesTo) == "string"
        and string.lower(upgradesTo) == string.lower(target)
    then
        return true, "engine"
    end

    if IsEngineFunction(structure.CanBuild) then
        local readOk, canBuild = pcall(function()
            return structure:CanBuild(target)
        end)
        if readOk and canBuild then
            return true, "canbuild"
        end
    end

    return false, "tech"
end

--- v47: the lower tier was ordered but not a single brick has been laid yet (the
--- cell has no foundation). If an engineer that can do better is free - it can
--- place the asked-for blueprint itself, or it is a higher tier than the one
--- already walking - it takes the order and the walking worker is called off. The
--- domain then gets the right builder from the start instead of a downgrade
--- nobody needed, and no foundation is torn down to do it.
function Cascade.TryPreemptTier(domain, job)
    if job.Kind ~= "rebuild" or job.Target ~= false or (job.WorkerCount or 0) == 0 then
        return false
    end
    if not job.TierUpBp or (job.TierPreemptions or 0) >= Cascade.PreemptAttempts then
        return false
    end
    if not IsEngineFunction(IssueClearCommands) then
        return false
    end

    -- How good is what is walking right now - and has it started? The structure
    -- snapshot lags one scan, so the unit state is the authority here: an engineer
    -- that is Building has already put something on the cell, and a better engineer
    -- could only replace it by reclaiming that foundation first. That is never done
    -- behind the player's back: the placed building is finished, and the tier is
    -- reached by the upgrade chain afterwards.
    local currentTier = 0
    for unit in pairs(job.Workers) do
        if IsEngineFunction(unit.IsUnitState) then
            local stateRead, started = pcall(function()
                return unit:IsUnitState("Building") or unit:IsUnitState("Repairing")
            end)
            if stateRead and started then
                return false
            end
        end

        local tier = ParseTechTier(unit) or 0
        if tier > currentTier then
            currentTier = tier
        end
    end

    local best, bestResolved = false, false
    local bestScore, bestDist = false, K.MaximumFiniteInput
    local units = CollectAutoRecruitUnits(domain.Owner)
    for _, unit in pairs(units or {}) do
        if IsEntity(unit) and not unit.Dead and unit.Army == domain.Owner
            and job.Workers[unit] == nil
            and JobByUnit[unit] == nil
            and domain.AutoExcluded[unit] == nil
            and IsUnitAllowedForAutomaticJob(domain, unit)
            and CheckFreeUnitState(unit, domain.Owner)
        then
            local exact = CanEngineerBuildBlueprint(unit, job.TierUpBp)
            local tier = ParseTechTier(unit) or 0
            if exact or tier > currentTier then
                local capOk, resolvedOrReason = JobCapabilityOk(job, unit)
                if capOk and type(resolvedOrReason) == "string" then
                    local pathRead, canPath = pcall(function()
                        return unit:CanPathTo(job.Pos)
                    end)
                    if pathRead and canPath ~= false then
                        local score = (exact and 1000 or 0) + tier * 100
                        local pos = ReadUnitPosition(unit)
                        local dist = pos and DistanceSquared2D(pos, job.Pos) or K.MaximumFiniteInput
                        -- [DESYNC-FIX Z5] При равном счёте И равном расстоянии
                        -- выбор раньше оставался за порядком
                        -- brain:GetListOfUnits(), а он не является контрактом
                        -- между клиентами (см. desync-probe). Тай-брейк по
                        -- EntityId и позиции, как в компараторах Z1.
                        local better = false
                        if bestScore == false or score > bestScore then
                            better = true
                        elseif score == bestScore then
                            if dist < bestDist then
                                better = true
                            elseif dist == bestDist and best ~= false then
                                better = CompareEntityOrder(
                                    unit.EntityId,
                                    pos,
                                    best.EntityId,
                                    ReadUnitPosition(best)
                                ) < 0
                            end
                        end
                        if better then
                            best, bestResolved, bestScore, bestDist = unit, resolvedOrReason, score, dist
                        end
                    end
                end
            end
        end
    end

    if not best then
        return false
    end

    local release = {}
    for unit in pairs(job.Workers) do
        table.insert(release, unit)
    end
    for index = 1, table.getn(release) do
        ReleaseJobWorker(domain, job, release[index], true)
    end

    job.TierPreemptions = (job.TierPreemptions or 0) + 1
    job.TierOrderedBp = false
    job.TierUpAttempts = 0
    JobsMetrics.TierPreemptions = (JobsMetrics.TierPreemptions or 0) + 1

    if not IssueJobOrder(domain, job, best, bestResolved) then
        -- The better engineer could not be sent after all: keep the slot open
        -- without bouncing between engineers every pass.
        job.TierPreemptDue = JobsTickCounter + Cascade.UpgradeRetryScans
        return false
    end

    JobsDirty = true
    LOG(string.format(
        "Supreme Commander Domain E4: job %s handed to a tier %d engineer at (%.1f, %.1f) before the lower tier was started (attempt %d)",
        tostring(job.Key),
        ParseTechTier(best) or 0,
        job.Pos[1],
        job.Pos[3],
        job.TierPreemptions
    ))

    return true
end

--- v47: the waiting half of the cascade.
---
--- 1) Until somebody can build what the domain lost, the order waits: the first
---    minute at the requested tier, then one tier lower every three minutes. It
---    is never dropped - only deferred - so a T3 shield comes back as soon as a
---    T3 engineer exists, even if that is ten minutes later.
--- 2) When a lower tier is standing where the request is, the requested
---    blueprint is ordered onto the same cell (the engine upgrades in place) and
---    the job stays open until that building is there.
function Cascade.Process(domain, job, rec)
    if job.Kind ~= "rebuild" then
        return false
    end

    if job.TierDueTick == false then
        job.TierDueTick = (job.CreatedTick or JobsTickCounter) + Cascade.FirstWaitScans
    end

    if job.TierPhase == "upgrade" then
        -- 2z) The interim building was destroyed while the request was still
        -- open (a lower tier is easy prey). This cell keeps ONE order: the same
        -- job drops back to its build phase with the tiers already allowed, so
        -- no second rebuild is queued on a cell where one building stands.
        if job.TierUpBp and (not rec or rec.Dead) then
            -- v62: a finished upgrade replaces the unit. What stands on the cell
            -- is taken over at once, without waiting for a free engineer.
            local successor = Cascade.LiveStructureAtCell(domain, job.Pos)
            if successor then
                job.Target = successor
                job.AdoptedTick = JobsTickCounter
                return true
            end
            job.TierPhase = false
            job.TierUpAttempts = 0
            job.TierUpRetryTick = 0
            job.TierTried = false
            job.TierStepBp = false
            job.TierAwaitingBp = false
            job.Target = false
            job.FoundedProgress = false
            job.WorkStartedTick = false
            job.TierDueTick = 0
            JobsMetrics.CascadeRestarts = (JobsMetrics.CascadeRestarts or 0) + 1
            JobsDirty = true
            LOG(string.format(
                "Supreme Commander Domain E4: job %s lost its interim building at (%.1f, %.1f) - rebuilding it, still asking for %s",
                tostring(job.Key),
                job.Pos[1],
                job.Pos[3],
                tostring(job.TierUpBp)
            ))
            return false
        end

        -- 2a) The asked-for building is standing: the request is satisfied.
        if rec and Cascade.IsRequested(rec.Bp, job.TierUpBp) then
            if job.Target then
                Approval.RestoreQueue(domain, job, job.Target)
                Approval.RestoreOrders(domain, job, job.Target)
                Approval.RestoreAssists(domain, job, job.Target)
            end
            FinishJob(domain, job, "restored to the asked-for building", false)
            return true
        end

        -- v63: the player stopped the upgrade - leave the building as it is,
        -- forget what the lost one was told to do, and never push it again.
        local upgrade = rec and Cascade.UpgradeState(job, rec)
        if upgrade == "wait" then
            return false
        elseif upgrade == "cancelled" then
            Approval.ForgetQueue(job.Pos)
            Approval.ForgetOrders(job.Pos)
            Approval.ForgetAssists(job.Pos)
            ScanMemory.DropPendingRebuild(domain, job.Pos)
            FinishJob(domain, job, "upgrade cancelled by the player", true)
            return true
        end

        -- 2b) Order the next upgrade step when nobody is on it and the retry
        --     clock allows. The chain is walked one step at a time: a T1 HQ becomes
        --     a T2 HQ first, a T3 HQ only after that (the engine refuses to skip).
        --
        --     The next rung is recomputed every pass: as soon as an upgrade lands
        --     the chain moves on, and a new rung starts with a fresh budget
        --     instead of waiting out the retry pause of the rung before it.
        -- 2b') An upgrade of this very structure is running: the engine swaps the
        --      blueprint only when that construction finishes, so the same rung
        --      must not be ordered again. The retry budget is refunded, otherwise
        --      a slow upgrade would burn every attempt and look abandoned.
        if rec and rec.BeingBuilt then
            job.TierUpAttempts = 0
            job.TierUpRetryTick = 0
            job.TierAwaitingBp = false
            return false
        end

        -- v62: the old unit is not "being built" while it upgrades itself (nor
        -- while it still produces). Judging that as a refusal marked the right
        -- rung as tried and sent the factory to the HQ rung instead.
        if rec and job.TierAwaitingBp
            and Cascade.UpgradeRunning(rec.Unit, job.TierAwaitingBp)
        then
            job.TierUpAttempts = 0
            job.TierAwaitingTick = JobsTickCounter
            return false
        end

        if rec and not rec.BeingBuilt
            and Cascade.WrongVariant(rec.Bp, job.TierUpBp)
        then
            LOG(string.format(
                "Supreme Commander Domain E4: job %s closed - %s at (%.1f, %.1f) is another factory variant than the lost %s",
                tostring(job.Key),
                tostring(rec.Bp),
                job.Pos[1],
                job.Pos[3],
                tostring(job.TierUpBp)
            ))
            FinishJob(domain, job, "another factory variant stands here", true)
            return true
        end

        -- v56: did the engine take the rung we ordered? A refused upgrade throws
        -- nothing, it is ignored - and then the request sat there for ever while
        -- the building stayed a tier below. If the blueprint did not move and
        -- nothing is under construction, that rung is recorded as tried and the
        -- next pass picks another one.
        if rec and job.TierAwaitingBp
            and JobsTickCounter - (job.TierAwaitingTick or 0) >= Cascade.RungProbeScans
        then
            local moved = type(rec.Bp) == "string" and type(job.TierAwaitingFrom) == "string"
                and string.lower(rec.Bp) ~= string.lower(job.TierAwaitingFrom)
            if not moved then
                job.TierTried = job.TierTried or {}
                job.TierTried[job.TierAwaitingBp] = true
                job.TierStepBp = false
                job.TierUpRetryTick = 0
                JobsMetrics.CascadeSilentRefusals = (JobsMetrics.CascadeSilentRefusals or 0) + 1
                JobsDirty = true
                if not job.TierRefusedLogged then
                    job.TierRefusedLogged = true
                    LOG(string.format(
                        "Supreme Commander Domain E4: job %s asked %s at (%.1f, %.1f) to become %s and the engine did not take it - trying another rung of the chain",
                        tostring(job.Key),
                        tostring(job.TierAwaitingFrom or "?"),
                        job.Pos[1],
                        job.Pos[3],
                        tostring(job.TierAwaitingBp)
                    ))
                end
            end
            job.TierAwaitingBp = false
        end

        local stepBp = false
        if rec and job.TierUpBp and not Cascade.IsRequested(rec.Bp, job.TierUpBp) then
            stepBp = Cascade.ChooseRung(rec.Unit, rec.Bp, job.TierUpBp, job.TierTried)
            if stepBp and stepBp ~= job.TierStepBp then
                job.TierStepBp = stepBp
                job.TierStepFrom = rec.Bp
                job.TierUpAttempts = 0
                job.TierUpRetryTick = 0
                job.TierGaveUpLogged = false
                JobsDirty = true
            end
        end

        -- v52: the order no longer needs a free engineer - the structure builds
        -- itself up - so an engineer that the roster already parked on the job
        -- (assisting the running upgrade) must not hold it back.
        if (job.TierUpAttempts or 0) < Cascade.UpgradeAttempts
            and JobsTickCounter >= (job.TierUpRetryTick or 0)
        then
            -- A factory the player is producing from stays untouched for now: an
            -- upgrade order drops whatever it was building, and the mod never
            -- throws away the player's queue to reach its own goal.
            if rec and rec.IsFactory and Cascade.FactoryBusy(rec, stepBp) then
                job.TierUpRetryTick = JobsTickCounter + Cascade.UpgradeRetryScans
                if not job.TierBusyLogged then
                    job.TierBusyLogged = true
                    JobsMetrics.CascadeUpgradeWaits = (JobsMetrics.CascadeUpgradeWaits or 0) + 1
                    JobsDirty = true
                    LOG(string.format(
                        "Supreme Commander Domain E4: job %s keeps the factory at (%.1f, %.1f) as it is while it produces - the upgrade to %s waits",
                        tostring(job.Key),
                        job.Pos[1],
                        job.Pos[3],
                        tostring(job.TierUpBp)
                    ))
                end
                return false
            end

            if stepBp and rec then
                -- v52: the structure upgrades itself (IssueUpgrade). No engineer
                -- is needed and none could ever have qualified - see
                -- Cascade.OrderUpgrade.
                Cascade.OrderUpgrade(domain, job, stepBp, rec.Unit, rec.Bp)
            elseif not job.TierNoStepLogged then
                job.TierNoStepLogged = true
                JobsMetrics.CascadeNoStep = (JobsMetrics.CascadeNoStep or 0) + 1
                JobsDirty = true
                LOG(string.format(
                    "Supreme Commander Domain E4: job %s cannot upgrade %s to %s at (%.1f, %.1f) - no in-place chain; the request stays open",
                    tostring(job.Key),
                    tostring(rec and rec.Bp or "nothing"),
                    tostring(job.TierUpBp),
                    job.Pos[1],
                    job.Pos[3]
                ))
            end
        elseif (job.TierUpAttempts or 0) >= Cascade.UpgradeAttempts
            and not job.TierGaveUpLogged
        then
            -- v52: silence was the worst part of the report - say it once, then
            -- keep the request open without burning orders every pass.
            job.TierGaveUpLogged = true
            JobsMetrics.CascadeGaveUp = (JobsMetrics.CascadeGaveUp or 0) + 1
            JobsDirty = true
            LOG(string.format(
                "Supreme Commander Domain E4: job %s stopped ordering the upgrade to %s at (%.1f, %.1f) after %d attempts - the request stays open and the tier chain keeps its place in the queue",
                tostring(job.Key),
                tostring(job.TierUpBp),
                job.Pos[1],
                job.Pos[3],
                job.TierUpAttempts
            ))
        end

        return false
    end

    -- 1a) A better engineer is free and nothing was started yet: it takes over
    --     the order that is still walking (see Cascade.TryPreemptTier).
    if JobsTickCounter >= (job.TierPreemptDue or 0) and Cascade.TryPreemptTier(domain, job) then
        return false
    end

    -- 1) Still waiting for a builder: one more tier down after each wait.
    if job.Target == false and (job.WorkerCount or 0) == 0
        and JobsTickCounter >= job.TierDueTick
        and (job.TierSkip or 0) < Cascade.MaxSkip
    then
        job.TierSkip = (job.TierSkip or 0) + 1
        job.TierDueTick = JobsTickCounter + Cascade.StepScans
        JobsMetrics.TierWaiting = (JobsMetrics.TierWaiting or 0) + 1
        JobsDirty = true
        LOG(string.format(
            "Supreme Commander Domain E4: job %s waits for an engineer able to build %s at (%.1f, %.1f) in domain %d - one more tier allowed (step %d)",
            tostring(job.Key),
            tostring(job.BlueprintId),
            job.Pos[1],
            job.Pos[3],
            domain.Id,
            job.TierSkip
        ))
    end

    return false
end

local function ProcessJob(domain, job)
    -- 1) prune dead, aborted/idle, or manually-overridden workers
    PruneJobWorkers(domain, job)

    -- 2) target lifecycle
    local rec = false
    if job.Target then
        local aliveRead, alive = pcall(function()
            return IsEntity(job.Target) and not job.Target.Dead
        end)
        if not aliveRead or not alive then
            if job.Kind == "rebuild" then
                -- v53: an in-place upgrade replaces the unit, so the job's target
                -- dies exactly when the chain took a step. Whatever stands on the
                -- cell now is that step - adopt it instead of calling the interim
                -- lost and ordering the old tier under it again.
                local replacement = Cascade.LiveStructureAtCell(domain, job.Pos, job.TierUpBp)
                if replacement then
                    job.Target = replacement
                    job.FoundedProgress = false
                    job.WorkStartedTick = false
                    job.AdoptedTick = JobsTickCounter
                    JobsDirty = true
                    -- v55: the rung the chain just took inherits the rally point,
                    -- the standing orders and the assisting engineers of the
                    -- building it replaced.
                    Approval.RestoreOrders(domain, job, replacement)
                    Approval.RestoreAssists(domain, job, replacement)
                    return false
                end

                job.Target = false
                job.FoundedProgress = false
                job.WorkStartedTick = false
            else
                FinishJob(domain, job, "target lost", true)
                return
            end
        else
            rec = domain.Structures[job.Target]
            if rec == nil then
                if job.Kind == "rebuild" then
                    -- v53: a unit adopted one pass ago is not in the snapshot yet.
                    -- Waiting is right; dropping the target here is what turned
                    -- adoption into an endless rebuild on the same cell.
                    if job.AdoptedTick and JobsTickCounter - job.AdoptedTick <= 3 then
                        return false
                    end

                    job.Target = false
                    job.FoundedProgress = false
                    job.WorkStartedTick = false
                    job.AdoptedTick = false
                else
                    FinishJob(domain, job, "target missing from snapshot", true)
                    return
                end
            else
                job.AdoptedTick = false
            end
        end
    end

    -- 2c) the tier cascade: waiting for a builder, or pushing the interim
    --     building up to what the domain lost (v47).
    if Cascade.Process(domain, job, rec) then
        return
    end

    -- 3) completion checks
    if job.Target and rec then
        if job.Kind == "repair" then
            if job.ShieldRecharge then
                -- v38: a dome job is done when the shield itself is full.
                local ratio = Park.Ratio(job.Target)
                if ratio == false or ratio >= Park.FullRatio then
                    JobsMetrics.ShieldRecharged = (JobsMetrics.ShieldRecharged or 0) + 1
                    FinishJob(domain, job, "shield recharged", false)
                    return
                end
            elseif rec.Hp >= K.RepairHealthThreshold then
                FinishJob(domain, job, "repaired", false)
                return
            end
        else
            if not rec.BeingBuilt then
                -- v47: the lower tier is standing, but the rebuild asked for a
                -- higher one. The job does not close: it switches to the upgrade
                -- phase and keeps the request, so nothing is silently lost.
                if job.TierUpBp and not Cascade.IsRequested(rec.Bp, job.TierUpBp) then
                    if job.TierPhase ~= "upgrade" then
                        job.TierPhase = "upgrade"
                        job.FoundedProgress = false
                        job.TierUpRetryTick = JobsTickCounter + 1
                        JobsDirty = true

                        -- The builders of the lower tier are done with it: they go
                        -- home (the parking manager picks them up) so the upgrade
                        -- can be given to whoever can actually place it.
                        local release = {}
                        for unit in pairs(job.Workers) do
                            table.insert(release, unit)
                        end
                        for index = 1, table.getn(release) do
                            ReleaseJobWorker(domain, job, release[index], true)
                        end
                        LOG(string.format(
                            "Supreme Commander Domain E4: job %s put %s at (%.1f, %.1f); waiting to upgrade it to %s",
                            tostring(job.Key),
                            tostring(rec.Bp),
                            job.Pos[1],
                            job.Pos[3],
                            tostring(job.TierUpBp)
                        ))
                    end
                    return
                end

                Approval.RestoreQueue(domain, job, job.Target)
                Approval.RestoreOrders(domain, job, job.Target)
                Approval.RestoreAssists(domain, job, job.Target)
                FinishJob(domain, job, "construction finished", false)
                return
            end

            if job.WorkerCount == 0 and job.FoundedProgress ~= false
                and rec.Progress > job.FoundedProgress + 0.001
            then
                JobsMetrics.ExternalTakeovers = JobsMetrics.ExternalTakeovers + 1
                FinishJob(domain, job, "externally taken over", true)
                return
            end
        end
    end

    -- 4) progress tracking and post-start escalation
    local progressMetric = false
    if job.Target and rec then
        if job.Kind == "repair" then
            if job.ShieldRecharge then
                local ratio = Park.Ratio(job.Target)
                progressMetric = (ratio == false) and false or ratio
            else
                progressMetric = rec.Hp
            end
        elseif rec.BeingBuilt then
            progressMetric = rec.Progress
        end
    end

    -- WorkStartedTick runs ONLY once every currently assigned worker has
    -- actually begun repairing/building (never while driving to the target).
    local allStarted = AllWorkersStartedJob(job)
    if allStarted then
        if job.WorkStartedTick == false then
            job.WorkStartedTick = JobsTickCounter
            job.LastProgressTick = JobsTickCounter
            if progressMetric ~= false then
                job.LastProgress = progressMetric
            end
        end
    else
        job.WorkStartedTick = false
    end

    if progressMetric ~= false then
        local progressed = progressMetric > job.LastProgress + 0.0001
        if progressed then
            if job.Kind == "repair" and job.WorkerCount == 0
                and job.LastProgress > 0
            then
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
        end

        local maxWorkers = GetMaxWorkersForJob(job)
        local offerCap = GetDomainWorkerOfferCap(domain)
        if allStarted
            and job.WorkStartedTick ~= false
            and job.WorkerCount > 0
            and job.WorkerCount < maxWorkers
            and domain.JobWorkersCount < offerCap
        then
            local shouldEscalate = false
            local activeTicks = JobsTickCounter - job.WorkStartedTick
            local stallTicks = JobsTickCounter - job.LastProgressTick

            if job.Kind == "repair" then
                -- Solo repair by default (1 engineer); allow at most +1 weak
                -- assist (MaxWorkersPerRepairJob = 2) ONLY after actual repair
                -- has stalled under fire/economy or dragged on for 30s with no
                -- unstaffed rebuild waiting.
                if not progressed and stallTicks >= K.RepairStallWindowScans then
                    shouldEscalate = true
                elseif activeTicks >= K.RepairSlowAssistWindowScans
                    and not DomainHasRebuildNeedingWorkers(domain)
                then
                    shouldEscalate = true
                end
            elseif job.Anchor or not DomainHasRebuildNeedingWorkers(domain) then
                -- Staff unworked rebuilds 1:1 first; once every buildable
                -- rebuild has a worker (or for manual anchors), ramp +1 helper.
                if not progressed and stallTicks >= K.RebuildStallWindowScans then
                    shouldEscalate = true
                elseif activeTicks >= K.RebuildAssistIntervalScans then
                    shouldEscalate = true
                end
            end

            if shouldEscalate then
                job.LastProgressTick = JobsTickCounter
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

    -- 5) fill vacant primary slot / resume after a lost worker
    if job.WorkerCount == 0 and JobsTickCounter >= (job.OrderBackoff or 0) then
        local resumed = job.EverWorked
        local ok = AssignJobWorker(domain, job)
        if ok and resumed then
            JobsMetrics.Resumes = JobsMetrics.Resumes + 1
            if (job.ResumeLogs or 0) < 3 then
                job.ResumeLogs = (job.ResumeLogs or 0) + 1
                LOG(string.format(
                    "Supreme Commander Domain E4: job %s resumed with a new worker",
                    job.Key
                ))
            end
        elseif not ok then
            RotateBlockedRebuildToBacklog(domain, job)
        end
    end
end

FetchStructureList = function(owner)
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

local function CollectOwnerBuilderFocus(owner)
    if Memo ~= false then
        local cached = Memo.BuilderFocus[owner]
        if cached ~= nil then
            return cached
        end
    end

    local info = {
        FocusBuilder = {},
        ActiveFocus = {},
    }

    local units = false
    local brains = ArmyBrains
    if type(brains) == "table" and type(brains[owner]) == "table"
        and IsEngineFunction(brains[owner].GetListOfUnits)
        and categories and categories.ENGINEER
    then
        local ok, list = pcall(function()
            return brains[owner]:GetListOfUnits(categories.ENGINEER, false)
        end)
        if ok and type(list) == "table" then
            units = list
        end
    end
    if not units then
        units = CollectAutoRecruitUnits(owner)
    end
    if type(units) ~= "table" then
        return info
    end

    for _, eng in pairs(units) do
        local aliveOk, alive = pcall(function()
            return IsEntity(eng) and not eng.Dead and eng.Army == owner
        end)
        if aliveOk and alive and IsEngineFunction(eng.GetFocusUnit) then
            local focusOk, focus = pcall(function()
                return eng:GetFocusUnit()
            end)
            if focusOk and focus ~= nil and focus ~= false then
                if info.FocusBuilder[focus] == nil then
                    info.FocusBuilder[focus] = eng
                end
                local paused = false
                if IsEngineFunction(eng.IsPaused) then
                    local pauseOk, isPaused = pcall(function()
                        return eng:IsPaused()
                    end)
                    paused = pauseOk and isPaused == true
                end
                if not paused and JobByUnit[eng] == nil then
                    info.ActiveFocus[focus] = true
                end
            end
        end
    end

    if Memo ~= false then
        Memo.BuilderFocus[owner] = info
    end

    return info
end

local function HasActiveExternalRepairer(unit)
    if type(unit) ~= "table" and type(unit) ~= "userdata" then
        return false
    end
    local ok, hasLive = pcall(function()
        if type(unit.Repairers) ~= "table" then
            return false
        end
        for _, eng in pairs(unit.Repairers) do
            if IsEntity(eng) and not eng.Dead and JobByUnit[eng] == nil then
                local paused = IsEngineFunction(eng.IsPaused) and eng:IsPaused()
                if not paused then
                    return true
                end
            end
        end
        return false
    end)
    return ok and hasLive == true
end

local function IsUnitConfirmedDead(unit)
    if unit == nil or unit == false then
        return false
    end

    local ok, dead = pcall(function()
        if not IsEntity(unit) or unit.Dead then
            return true
        end
        if IsEngineFunction(unit.BeenDestroyed) and unit:BeenDestroyed() then
            return true
        end
        return false
    end)
    if not ok then
        return false
    end
    return dead == true
end

-- `jobTargets` is an optional unit -> true set built once per domain scan; the
-- per-structure question "is this structure somebody's job target?" otherwise
-- costs one loop over every job of the domain.
local function IsTargetOfAnyJob(domain, unit, jobTargets)
    if jobTargets ~= nil then
        return jobTargets[unit] == true
    end

    for _, job in pairs(DomainJobs(domain)) do
        if job.Target == unit then
            return true
        end
    end
    return false
end

local function BlueprintIdsMatchForRebuild(unitBp, expectedBp)
    if not unitBp or not expectedBp then
        return true
    end
    if unitBp == expectedBp or string.lower(unitBp) == string.lower(expectedBp) then
        return true
    end
    return BlueprintUpgradesFrom(unitBp, expectedBp)
        or BlueprintUpgradesFrom(expectedBp, unitBp)
end

local function BlueprintMatchesRebuildJob(unitBp, job)
    if not unitBp then
        return true
    end
    if job.OrderedBlueprintId and BlueprintIdsMatchForRebuild(unitBp, job.OrderedBlueprintId) then
        return true
    end
    if job.BlueprintId and BlueprintIdsMatchForRebuild(unitBp, job.BlueprintId) then
        return true
    end
    return (not job.OrderedBlueprintId) and (not job.BlueprintId)
end

local function FindUnattachedRebuildForStructure(domain, unit, rec, jobTargets)
    if IsTargetOfAnyJob(domain, unit, jobTargets) then
        return false
    end

    local prevRec = domain.Structures[unit]
    if not rec.BeingBuilt then
        -- Pre-existing completed structures (such as intact 1x1 neighbour
        -- walls 1.0 m away) were already standing on the previous scan and
        -- must NEVER auto-complete an adjacent wall's rebuild job.
        if prevRec ~= nil and not prevRec.BeingBuilt then
            return false
        end
    elseif domain.IgnoredStructures[unit] ~= nil then
        return false
    end

    local jobs = DomainJobs(domain)
    local exact = jobs["rebuild:" .. PositionKey(rec.Pos)]
    if exact and exact.Kind == "rebuild" and exact.Target == false
        and BlueprintMatchesRebuildJob(rec.Bp, exact)
        and DistanceSquared2D(exact.Pos, rec.Pos) <= K.RebuildExactCellSnapSq
    then
        return exact
    end

    local best = false
    local bestDist = K.RebuildDowngradeSnapSq + 0.01
    for _, job in pairs(jobs) do
        if job.Kind == "rebuild" and job.Target == false
            and BlueprintMatchesRebuildJob(rec.Bp, job)
        then
            local maxSnapSq = K.RebuildExactCellSnapSq
            if job.OrderedBlueprintId and job.BlueprintId
                and job.OrderedBlueprintId ~= job.BlueprintId
            then
                maxSnapSq = K.RebuildDowngradeSnapSq
            end
            local dist = DistanceSquared2D(job.Pos, rec.Pos)
            if dist <= maxSnapSq and dist < bestDist then
                best = job
                bestDist = dist
            end
        end
    end

    return best
end

-- E4: rebuild jobs are per domain, but one cell can sit inside two overlapping
-- domains of the same army (the stress test drew overlapping rectangles). Both
-- domains then ordered their own foundation on the same cell and the two
-- buildings finished inside each other. A rebuilt cell therefore belongs to
-- exactly one domain of the owner: every rebuild job and every queued entry
-- claims its cell for the whole pass, and the claim is rebuilt per pass.
function ScanMemory.RebuildClaims(owner)
    if Memo ~= false then
        local cached = Memo.RebuildClaims
        if cached ~= nil and cached.Owner == owner then
            return cached.Cells
        end
    end

    local cells = {}
    for _, other in pairs(Domains) do
        if other.Owner == owner then
            for _, job in pairs(DomainJobs(other)) do
                if job.Kind == "rebuild" then
                    cells[PositionKey(job.Pos)] = other.Id
                end
            end
            local pending = DomainPendingRebuilds(other)
            for index = 1, table.getn(pending) do
                cells[PositionKey(pending[index].Pos)] = other.Id
            end
        end
    end

    if Memo ~= false then
        Memo.RebuildClaims = { Owner = owner, Cells = cells }
    end
    return cells
end

local function DrainPendingRebuilds(domain, seenCompletedByKey)
    local pending = DomainPendingRebuilds(domain)
    if table.getn(pending) == 0 then
        return
    end

    -- v33: a cold domain keeps its queue as it is; the entries are promoted when
    -- the domain goes hot or an engineer is assigned to it.
    if not CanWorkDomain(domain) then
        return
    end

    local claims = ScanMemory.RebuildClaims(domain.Owner)
    local remaining = {}
    for index = 1, table.getn(pending) do
        local item = pending[index]
        local posKey = PositionKey(item.Pos)
        local jobs = DomainJobs(domain)
        local claimedBy = claims[posKey]
        if (seenCompletedByKey and seenCompletedByKey[posKey] ~= nil)
            or jobs[item.Key] ~= nil
            or Approval.CheckPosition(item.Pos)
            or (claimedBy ~= nil and claimedBy ~= domain.Id)
        then
            -- Already rebuilt, already promoted, or demolished on purpose by the
            -- owner (the entry is dropped, not kept for later).
        else
            local created = CreateJob(
                domain,
                item.Key,
                "rebuild",
                item.Pos,
                item.BlueprintId,
                false,
                false
            )
            if created then
                if item.AlreadyCounted and JobsMetrics.RebuildCreated > 0 then
                    JobsMetrics.RebuildCreated = JobsMetrics.RebuildCreated - 1
                end
                if created.CreatedTick == JobsTickCounter then
                    RecordModBuild(domain, item.Pos, item.BlueprintId)
                end
            else
                table.insert(remaining, item)
            end
        end
    end

    domain.PendingRebuilds = remaining
end

--- Auto-recruited engineers are the domain's own request, so a cold domain lets
--- them go: only engineers the player pinned stay. They are hired again the
--- moment the domain is switched hot.
local function ReleaseAutoMembers(domain)
    local members = {}
    for unit in pairs(domain.Members) do
        if domain.ExplicitMembers[unit] ~= true then
            table.insert(members, unit)
        end
    end

    for index = 1, table.getn(members) do
        local unit = members[index]
        domain.Members[unit] = nil
        domain.AutoExcluded[unit] = nil
        if EngineerDomainByUnit[unit] == domain.Id then
            EngineerDomainByUnit[unit] = nil
        end
        Moves.Cancel(domain.Id, unit)
    end

    return table.getn(members)
end

--- "All rebuild requests are interrupted, not deleted": every rebuild job is
--- turned back into a queued entry on its own cell, everything else is closed,
--- and the workers are released.
local function SuspendDomainJobs(domain)
    local jobs = DomainJobs(domain)
    local keys = {}
    for key in pairs(jobs) do
        table.insert(keys, key)
    end

    local queued = 0
    for index = 1, table.getn(keys) do
        local job = jobs[keys[index]]
        if job then
            local key, pos, bpId, kind = job.Key, job.Pos, job.BlueprintId, job.Kind
            FinishJob(domain, job, "domain cold", true)
            if kind == "rebuild" and bpId then
                if EnqueuePendingRebuild(domain, key, pos, bpId) then
                    queued = queued + 1
                end
            end
        end
    end

    return queued
end

--- Switches a domain between cold and hot. Returns true when anything changed.
function SetDomainActivity(domain, active)
    if type(domain) ~= "table" then
        return false
    end

    local hot = active and true or false
    if (domain.Active == true) == hot then
        return false
    end

    domain.Active = hot
    local queued, released = 0, 0
    if not hot then
        queued = SuspendDomainJobs(domain)
        released = ReleaseAutoMembers(domain)
    end

    JobsDirty = true
    PublishUpsert(domain)
    if queued > 0 or released > 0 then
        PublishStaff(domain)
    end

    LOG(string.format(
        "Supreme Commander Domain E4: domain %d is now %s (%d rebuild requests postponed, %d auto engineers released)",
        domain.Id,
        hot and "hot" or "cold",
        queued,
        released
    ))

    return true
end

--- "Change Activity" click: the domain under the cursor flips its activity.
function ToggleDomainActivityAt(data)
    local owner = GetRequestingArmy(data)
    if not owner then
        return false
    end

    local position = ReadPosition(data)
    if not position then
        LOG(string.format("Supreme Commander Domain E4: rejected invalid activity click from army %d", owner))
        return false
    end

    local domain = FindContainingDomain(owner, position)
    if not domain then
        LOG(string.format("Supreme Commander Domain E4: no owned domain at activity click for army %d", owner))
        return false
    end

    return SetDomainActivity(domain, domain.Active ~= true)
end

local function UpdateDomainRebuildDrought(domain, seenCompletedByKey)
    -- If any non-adopted rebuild job has just finished construction on this
    -- scan, reset the 1-minute drought clock before evaluating escalation.
    for _, job in pairs(DomainJobs(domain)) do
        if job.Kind == "rebuild" and not job.AdoptedUnfinished
            and IsRebuildJobCompletingNow(domain, job)
        then
            domain.RebuildDroughtStartTick = JobsTickCounter
        end
    end

    local prevCap = GetDomainWorkerOfferCap(domain)
    local unrebuilt = CountUnrebuiltStructures(domain)

    if unrebuilt <= 0 then
        domain.RebuildDroughtStartTick = false
        domain.RebuildDroughtBonus = 0
    else
        if not domain.RebuildDroughtStartTick then
            domain.RebuildDroughtStartTick = JobsTickCounter
        elseif JobsTickCounter - domain.RebuildDroughtStartTick >= K.RebuildDroughtThresholdScans then
            domain.RebuildDroughtBonus = (domain.RebuildDroughtBonus or 0) + 1
        end

        local maxExtra = math.max(
            0,
            math.min(unrebuilt, K.MaxDynamicJobWorkerCap) - K.JobWorkerCap
        )
        if (domain.RebuildDroughtBonus or 0) > maxExtra then
            domain.RebuildDroughtBonus = maxExtra
        end
    end

    local newCap = GetDomainWorkerOfferCap(domain)
    if newCap ~= prevCap then
        JobsDirty = true
        if newCap > prevCap then
            JobsMetrics.DroughtCapRaises = JobsMetrics.DroughtCapRaises + 1
            DrainPendingRebuilds(domain, seenCompletedByKey)
        end
    end

    if newCap ~= (domain.LastLoggedWorkerCap or K.JobWorkerCap) then
        domain.LastLoggedWorkerCap = newCap
        LOG(string.format(
            "Supreme Commander Domain E4: domain %d worker offer cap set to %d (unrebuilt %d)",
            domain.Id,
            newCap,
            unrebuilt
        ))
    end
end

-- Structures never move, so a position read is cached for the lifetime of the
-- unit (weak keys) instead of being re-read on every scan of every domain.
local StructurePositionCache = setmetatable({}, { __mode = "k" })

local function ReadStructurePosition(unit)
    local cached = StructurePositionCache[unit]
    if cached ~= nil then
        return cached
    end

    local posRead, pos = pcall(Cascade.Read.Position, unit)
    if posRead and type(pos) == "table"
        and IsFiniteNumber(pos[1]) and IsFiniteNumber(pos[3])
    then
        local record = { pos[1], pos[2], pos[3] }
        StructurePositionCache[unit] = record
        return record
    end

    StructurePositionCache[unit] = false
    return false
end

-- Reads the engine state of one structure exactly once per scan pass. Every
-- domain that contains this structure reuses this record, so a structure that
-- sits in overlapping domains is never read twice in the same pass.
ReadStructureSnapshot = function(unit, knownPosition)
    local passSnapshot = Memo ~= false and Memo.Snapshot or false
    if passSnapshot ~= false then
        local cached = passSnapshot[unit]
        if cached ~= nil then
            return cached
        end
    end

    local position = knownPosition or ReadStructurePosition(unit)
    if not position then
        return false
    end

    local snapshot = {
        Pos = position,
        Bp = false,
        Hp = 1,
        BeingBuilt = false,
        Progress = 0,
        OriginalBuilder = false,
        IsFactory = false,
        EntityId = false,
    }

    local idRead, entityId = pcall(Cascade.Read.EntityId, unit)
    if idRead then
        snapshot.EntityId = tonumber(entityId) or false
    end

    local bpRead, blueprint = pcall(Cascade.Read.UnitBlueprint, unit)
    if bpRead and type(blueprint) == "table" then
        snapshot.Bp = blueprint.BlueprintId or false
        snapshot.IsFactory = BlueprintIsFactory(blueprint)
    end

    local healthRead, health, maxHealth = pcall(Cascade.Read.Health, unit)
    if healthRead and type(health) == "number"
        and type(maxHealth) == "number" and maxHealth > 0
    then
        snapshot.Hp = health / maxHealth
    end

    local builtRead, beingBuilt = pcall(Cascade.Read.BeingBuilt, unit)
    if builtRead then
        snapshot.BeingBuilt = beingBuilt and true or false
    end

    if snapshot.BeingBuilt then
        local progressRead, progress = pcall(Cascade.Read.WorkProgress, unit)
        if progressRead and type(progress) == "number" then
            snapshot.Progress = progress
        end
    end

    local builderRead, nativeBuilder = pcall(Cascade.Read.Builder, unit)
    if builderRead and nativeBuilder then
        snapshot.OriginalBuilder = nativeBuilder
    end

    if passSnapshot ~= false then
        passSnapshot[unit] = snapshot
    end

    return snapshot
end

-- One enumeration per owner per pass, reused by every domain of that owner and
-- by the builder-focus scan. Returns false when the engine enumeration is
-- unavailable so callers keep their previous snapshot instead of rebuilding
-- the whole base.
CollectOwnerStructures = function(owner)
    if Memo ~= false then
        local cached = Memo.StructuresByOwner[owner]
        if cached ~= nil then
            return cached
        end
    end

    local list = FetchStructureList(owner)
    if list == false or list == nil then
        return false
    end

    local structures = {}
    for _, unit in pairs(list) do
        if IsEntity(unit) and not unit.Dead then
            local position = ReadStructurePosition(unit)
            if position then
                table.insert(structures, { Unit = unit, Pos = position })
            end
        end
    end

    if Memo ~= false then
        Memo.StructuresByOwner[owner] = structures
    end

    return structures
end

-- Cheap pre-filter per domain: structures outside the axis-aligned bounds can
-- never be inside the polygon, so the expensive per-structure record (health,
-- construction state, progress) is only built for structures that actually
-- belong to this domain. Cost per domain is therefore a handful of float
-- compares per structure plus one engine read per structure per pass.
local function CollectDomainStructureCandidates(domain, structures)
    local candidates = {}
    if structures == false then
        return false
    end

    local bounds = domain.Bounds
    local total = table.getn(structures)
    for index = 1, total do
        local entry = structures[index]
        local pos = entry.Pos
        if IsInsideBounds(domain, pos, K.DomainEdgeMargin) then
            local snapshot = ReadStructureSnapshot(entry.Unit, pos)
            if snapshot then
                table.insert(candidates, { Unit = entry.Unit, Snap = snapshot })
            end
        end
    end

    return candidates
end

--- v38: a domain with nothing broken puts its idle engineers on the domes.
--- Repairing a shield generator recharges the shield itself (FAF shield assist),
--- so between fights the domes are topped back up instead of the staff standing
--- around. Kept out of ScanStructuresForDomain: that function is at Lua 5.0's
--- 32-upvalue ceiling.
function ScanMemory.CreateShieldJobs(domain, seen)
    if not CanWorkDomain(domain) then
        return 0
    end

    -- v64: the dome job is created even while other work exists. The old
    -- "wait while anything is broken" gate starved a shield behind a long
    -- repair or a pending upgrade that never closed (field report: a damaged
    -- shield was never assisted). Real priority moved into the job cycle:
    -- shield recharges sort after every real repair and only ever receive
    -- engineers that no real job needs.
    local domes = {}
    for unit, rec in pairs(seen) do
        if not rec.BeingBuilt and Park.IsShield(unit) then
            local ratio = Park.Ratio(unit)
            if ratio and ratio < Park.RechargeRatio and Park.IsUp(unit) then
                table.insert(domes, { Unit = unit, Rec = rec, Ratio = ratio })
            end
        end
    end
    if table.getn(domes) == 0 then
        return 0
    end

    table.sort(domes, function(a, b)
        if a.Ratio ~= b.Ratio then
            return a.Ratio < b.Ratio
        end
        return (a.Unit.EntityId or 0) < (b.Unit.EntityId or 0)
    end)

    local created = 0
    for index = 1, table.getn(domes) do
        local entry = domes[index]
        -- v64: the gate that used to keep this function out of a busy domain
        -- also kept it out while its own job existed. Count a dome only when
        -- the key is really new, or every scan would inflate the metric.
        local key = "shield:" .. tostring(entry.Unit.EntityId or PositionKey(entry.Rec.Pos))
        if DomainJobs(domain)[key] == nil then
            local dome = CreateJob(
                domain,
                key,
                "repair",
                entry.Rec.Pos,
                entry.Rec.Bp,
                entry.Unit,
                false
            )
            if dome then
                dome.ShieldRecharge = true
                JobsMetrics.ShieldRecharges = (JobsMetrics.ShieldRecharges or 0) + 1
                created = created + 1
            end
        end
    end

    return created
end

local function ScanStructuresForDomain(domain, candidates, builderFocus)
    -- Enumeration unavailable this tick: keep the previous snapshot. Diffing
    -- against an empty world would spawn mass rebuild jobs.
    if candidates == false or candidates == nil then
        return false
    end

    local seen = {}
    local seenCompletedByKey = {}
    local seenBuildingByKey = {}
    local count = 0

    -- v55: who is assisting which building right now (one queue read per engineer
    -- per pass). Done before the diff so a building lost this pass is covered.
    Approval.CaptureAssists(domain)

    -- Lazily rebuilt unit -> true map of every job target in this domain; it is
    -- invalidated whenever a job is created, attached or finished below.
    local jobTargets = false
    local function CurrentJobTargets()
        if jobTargets == false then
            jobTargets = {}
            local jobs = DomainJobs(domain)
            for _, job in pairs(jobs) do
                if job.Target then
                    jobTargets[job.Target] = true
                end
            end
        end
        return jobTargets
    end

    for index = 1, table.getn(candidates) do
        local entry = candidates[index]
        local unit = entry.Unit
        local snapshot = entry.Snap
        if snapshot and IsEntity(unit) and not unit.Dead then
            local pos = snapshot.Pos
            if IsFiniteNumber(pos[1]) and IsFiniteNumber(pos[3])
                and IsInsideBounds(domain, pos, K.DomainEdgeMargin)
            then
                local rec = {
                    -- Kept so the vanished-structure pass can still ask the unit
                    -- itself for engine truth (SelfDestructThread).
                    Unit = unit,
                    Pos = { pos[1], pos[2], pos[3] },
                    Bp = snapshot.Bp,
                    Hp = snapshot.Hp,
                    BeingBuilt = snapshot.BeingBuilt,
                    Progress = snapshot.Progress,
                    IsFactory = snapshot.IsFactory and true or false,
                    EntityId = snapshot.EntityId,
                    InitialBuilder = false,
                    AbandonedSinceTick = false,
                    AbandonedProgress = 0,
                }

                Approval.EnsureReclaimVeto(unit)
                Approval.EnsureDeathVeto(unit)
                Approval.Validate(unit)
                -- Another structure standing here means the owner rebuilt the
                -- cell: the demolition record has done its job.
                Approval.ClearPosition(rec.Pos, rec.EntityId)
                -- v55: the record keeps its unit. The E5 fallback keyed off
                -- `rec.Unit` and always got nil, which is why a demolition log line
                -- read "entity ?", and the rally/standing orders of a structure can
                -- only be read from the unit itself.
                rec.Unit = unit
                Approval.CaptureQueue(domain, unit, rec)
                Approval.CaptureOrders(domain, rec)

                seen[unit] = rec
                local pKey = PositionKey(rec.Pos)
                if not rec.BeingBuilt then
                    ScanMemory.MarkCompleted(domain, pKey)
                end
                if rec.BeingBuilt then
                    seenBuildingByKey[pKey] = { Unit = unit, Rec = rec }
                else
                    seenCompletedByKey[pKey] = { Unit = unit, Rec = rec }
                end
                count = count + 1
            end
        end
    end
    JobsMetrics.StructuresSeen = JobsMetrics.StructuresSeen + count

    -- 0) Close repair/assist jobs whose target perished before allocating new
    --    rebuild jobs so freed slots and workers are immediately available on
    --    this same tick.
    local staleJobs = {}
    for _, job in pairs(DomainJobs(domain)) do
        if job.Kind ~= "rebuild" and job.Target then
            local aliveRead, alive = pcall(function()
                return IsEntity(job.Target) and not job.Target.Dead
            end)
            if not aliveRead or not alive or seen[job.Target] == nil then
                table.insert(staleJobs, job)
            end
        end
    end
    for index = 1, table.getn(staleJobs) do
        FinishJob(domain, staleJobs[index], "target lost", true)
        jobTargets = false
    end

    -- 1) REBUILD FIRST: structures that vanished from the snapshot take slot
    --    priority ahead of repairs, suppress peaceful in-place upgrades, and
    --    spill overflow into PendingRebuilds so nothing is lost on spikes.
    local vanishedList = {}
    for unit, rec in pairs(domain.Structures) do
        if seen[unit] == nil and rec.Bp then
            local vanishedKey = PositionKey(rec.Pos)
            local knownBuild = (ModBuildJournal[vanishedKey] ~= nil)
            if (not rec.BeingBuilt)
                or ScanMemory.WasCompleted(domain, vanishedKey)
                or knownBuild
            then
                table.insert(vanishedList, rec)
            else
                -- First seen under construction, never finished at this cell and
                -- never built by this domain: the owner cancelled the build or an
                -- enemy killed unfinished work, so it is not resurrected. Say so
                -- once (bounded) instead of failing silently.
                JobsMetrics.UnfinishedVanished = (JobsMetrics.UnfinishedVanished or 0) + 1
                ScanMemory.ExplainUnfinished(domain, rec, vanishedKey)
            end
        end
    end
    table.sort(vanishedList, function(a, b)
        if a.Pos[1] ~= b.Pos[1] then
            return a.Pos[1] < b.Pos[1]
        end
        if a.Pos[3] ~= b.Pos[3] then
            return a.Pos[3] < b.Pos[3]
        end
        -- [DESYNC-FIX Z1] rec.Bp — строка-идентификатор blueprint (addBp(rec.Bp)),
        -- а не таблица: tostring здесь не нужен. Далее EntityId (rec.Unit).
        -- См. REPORT.md §4.2.
        local bpA, bpB = a.Bp or "", b.Bp or ""
        if bpA ~= bpB then
            return bpA < bpB
        end
        local idA = (a.Unit and a.Unit.EntityId) or nil
        local idB = (b.Unit and b.Unit.EntityId) or nil
        return CompareNilLast(idA, idB) < 0
    end)

    local claims = ScanMemory.RebuildClaims(domain.Owner)
    for index = 1, table.getn(vanishedList) do
        local rec = vanishedList[index]
        local position = rec.Pos
        local pKey = PositionKey(position)
        local completedAtSpot = seenCompletedByKey[pKey]
        local buildingAtSpot = seenBuildingByKey[pKey]
        local peacefulUpgrade = (completedAtSpot ~= nil)
            or (buildingAtSpot ~= nil
                and buildingAtSpot.Rec.Bp
                and BlueprintUpgradesFrom(buildingAtSpot.Rec.Bp, rec.Bp))

        -- Three independent sources, so a broken callback cannot resurrect a
        -- building the owner destroyed on purpose: the intent recorded when the
        -- click happened, the same intent keyed by cell, and the engine's own
        -- self-destruct countdown flag left on the vanished unit.
        -- v53: the snapshot record can miss the entity id, and the veto must not
        -- depend on it - the unit object itself still knows its id, and the cell
        -- record is the second, position-based way in.
        local demolitionId = rec.EntityId
        if not demolitionId then
            demolitionId = Approval.Key(rec.Unit)
        end
        local demolitionReason = Approval.Consume(demolitionId)
        local demolitionSource = "intent"
        if not demolitionReason then
            demolitionReason = Approval.CheckPosition(position)
            demolitionSource = "cell"
        end
        if not demolitionReason and not Approval.WasCancelled(demolitionId)
            and ScanMemory.IsSelfDestructing(rec.Unit)
        then
            demolitionReason = "self-destruct"
            demolitionSource = "thread"
            Approval.RecordPosition(position, "self-destruct", demolitionId)
        end

        if demolitionReason then
            -- E5 hard rule: the owner destroyed this structure on purpose
            -- (Ctrl+K countdown completed, or its own army reclaimed the live
            -- building). It is not an accident, so it must not come back - and
            -- neither must a queued rebuild for this cell.
            ForgetModBuild(position)
            Approval.ForgetQueue(position)
            Approval.ForgetOrders(position)
            Approval.ForgetAssists(position)
            local droppedPending = ScanMemory.DropPendingRebuild(domain, position)
            local closedJobs = ScanMemory.CloseRebuildAt(domain, pKey)
            -- v52: the cell is not "waiting to be restored" any more - it is a
            -- hole the owner made on purpose, so the "once finished here" marker
            -- goes too.
            local forgotCell = ScanMemory.ForgetCell(domain, pKey)
            JobsMetrics.OwnerDemolitions = JobsMetrics.OwnerDemolitions + 1
            if closedJobs == 0 and rec.IsFactory then
                Approval.BridgeNotify("cancelled", domain, position)
            end
            if demolitionReason == "owner reclaim" then
                JobsMetrics.OwnerDemolitionsReclaim = JobsMetrics.OwnerDemolitionsReclaim + 1
            else
                JobsMetrics.OwnerDemolitionsSelfDestruct = JobsMetrics.OwnerDemolitionsSelfDestruct + 1
            end
            if Approval.Logs < Approval.LogLimit then
                Approval.Logs = Approval.Logs + 1
                LOG(string.format(
                    "Supreme Commander Domain E5: rebuild suppressed for owner-demolished %s at (%.1f, %.1f) in domain %d (%s, source %s, dropped %d queued, closed %d jobs, forgot %d cell markers)",
                    tostring(rec.Bp or "structure"),
                    position[1],
                    position[3],
                    domain.Id,
                    tostring(demolitionReason),
                    tostring(demolitionSource),
                    droppedPending,
                    closedJobs,
                    forgotCell
                ))
            end
        elseif not peacefulUpgrade then
            ScanMemory.ExplainUnmarkedLoss(domain, rec)
            local rebuildKey = "rebuild:" .. pKey
            -- Another domain of the same army may already own this cell. Two
            -- foundations on one cell finish inside each other, so only the
            -- first domain builds it.
            local claimedBy = claims[pKey]
            if claimedBy ~= nil and claimedBy ~= domain.Id then
                ScanMemory.NoteCrossDomainSkip(domain, rec, position, claimedBy)
            else
                -- v33: a cold domain without a manually assigned engineer does
                -- not act - the request is only queued and waits there.
                local job = false
                if CanWorkDomain(domain) then
                    job = CreateJob(
                        domain,
                        rebuildKey,
                        "rebuild",
                        position,
                        rec.Bp,
                        false,
                        false
                    )
                end
                if job then
                    claims[pKey] = domain.Id
                    if job.CreatedTick == JobsTickCounter then
                        RecordModBuild(domain, position, rec.Bp)
                    end
                elseif EnqueuePendingRebuild(domain, rebuildKey, position, rec.Bp) then
                    claims[pKey] = domain.Id
                end
            end
        end
    end

    DrainPendingRebuilds(domain, seenCompletedByKey)

    -- 2a) Fast rebuilds (e.g. T1 wall segments built by a T3 engineer in <1s)
    --     can go from ordered -> completed between two 5s scans without ever
    --     appearing as BeingBuilt: attach ONLY brand-new matching structures
    --     on the exact cell so intact neighbour walls never steal rebuilds.
    for unit, rec in pairs(seen) do
        if not rec.BeingBuilt then
            local fastRebuild = FindUnattachedRebuildForStructure(
                domain,
                unit,
                rec,
                CurrentJobTargets()
            )
            if fastRebuild and fastRebuild.Target == false
                and JobsTickCounter > fastRebuild.CreatedTick
            then
                fastRebuild.Target = unit
                jobTargets = false
            end
        end
    end

    -- 2b) Structures currently under construction: attach rebuild foundations,
    --     classify via the architect-of-change journal, or adopt an owner
    --     unfinished structure ONLY when its initial builder died AND
    --     construction did not continue for 15 seconds (3 scans).
    for unit, rec in pairs(seen) do
        if rec.BeingBuilt then
            local prevRec = domain.Structures[unit]
            local key = PositionKey(rec.Pos)
            local entry = ModBuildJournal[key]
            local jobs = DomainJobs(domain)
            local matchedRebuild = FindUnattachedRebuildForStructure(
                domain,
                unit,
                rec,
                CurrentJobTargets()
            )

            if IsTargetOfAnyJob(domain, unit, CurrentJobTargets()) then
                -- Already attached to an active rebuild or assist job.
            elseif matchedRebuild ~= false and matchedRebuild ~= nil then
                if matchedRebuild.Target == false then
                    matchedRebuild.Target = unit
                    matchedRebuild.FoundedProgress = rec.Progress
                    jobTargets = false
                end
                if entry ~= nil and entry.DomainId == domain.Id and entry.State ~= "foundation" then
                    entry.State = "foundation"
                end
            elseif entry ~= nil and entry.DomainId == domain.Id
                and domain.IgnoredStructures[unit] == nil
                and BlueprintIdsMatchForRebuild(rec.Bp, entry.BlueprintId)
            then
                local job = CreateJob(
                    domain,
                    "rebuild:" .. key,
                    "rebuild",
                    rec.Pos,
                    rec.Bp or entry.BlueprintId,
                    unit,
                    false
                )
                if job then
                    jobTargets = false
                end
                if job and job.Target == false then
                    job.Target = unit
                    job.FoundedProgress = rec.Progress
                    jobTargets = false
                end
                if entry.State ~= "foundation" then
                    entry.State = "foundation"
                end
            elseif jobs["assist:" .. tostring(unit.EntityId or PositionKey(rec.Pos))] ~= nil then
                -- Manual anchor job already owns this structure.
            else
                if domain.IgnoredStructures[unit] == nil then
                    -- Architect is the player/AI: remember the skip once.
                    domain.IgnoredStructures[unit] = true
                    JobsMetrics.ArchitectSkipped = JobsMetrics.ArchitectSkipped + 1
                    JobsDirty = true
                    LOG(string.format(
                        "Supreme Commander Domain E4: ignoring externally started construction at (%.1f, %.1f)",
                        rec.Pos[1],
                        rec.Pos[3]
                    ))
                end

                local ownerOk = (unit.Army == nil) or (unit.Army == domain.Owner)
                if ownerOk then
                    local unitSnapshot = ReadStructureSnapshot(unit)
                    local nativeBuilder = (unitSnapshot and unitSnapshot.OriginalBuilder) or false

                    local initialBuilder = nativeBuilder
                        or (prevRec and prevRec.InitialBuilder)
                        or (builderFocus and builderFocus.FocusBuilder[unit])
                        or false
                    rec.InitialBuilder = initialBuilder

                    if IsUnitConfirmedDead(initialBuilder) then
                        local activeExternal = (builderFocus and builderFocus.ActiveFocus[unit] == true)
                            or HasActiveExternalRepairer(unit)
                        if activeExternal then
                            rec.AbandonedSinceTick = false
                            rec.AbandonedProgress = rec.Progress
                        elseif prevRec == nil or not prevRec.AbandonedSinceTick then
                            rec.AbandonedSinceTick = JobsTickCounter
                            rec.AbandonedProgress = rec.Progress
                        elseif rec.Progress > (prevRec.AbandonedProgress or 0) + 0.0005 then
                            -- Another engineer briefly continued building:
                            -- restart the 15-second post-stall countdown.
                            rec.AbandonedSinceTick = JobsTickCounter
                            rec.AbandonedProgress = rec.Progress
                        else
                            rec.AbandonedSinceTick = prevRec.AbandonedSinceTick
                            rec.AbandonedProgress = prevRec.AbandonedProgress or rec.Progress
                            if JobsTickCounter - rec.AbandonedSinceTick >= K.AbandonedBuildWaitScans then
                                local adoptKey = "rebuild:" .. key
                                local adopted = CreateJob(
                                    domain,
                                    adoptKey,
                                    "rebuild",
                                    rec.Pos,
                                    rec.Bp,
                                    unit,
                                    false
                                )
                                if adopted then
                                    adopted.Target = unit
                                    jobTargets = false
                                    adopted.FoundedProgress = rec.Progress
                                    adopted.AdoptedUnfinished = true
                                    domain.IgnoredStructures[unit] = nil
                                    rec.AbandonedSinceTick = false
                                    JobsMetrics.AbandonedAdopted = JobsMetrics.AbandonedAdopted + 1
                                    LOG(string.format(
                                        "Supreme Commander Domain E4: adopted abandoned owner structure %s at (%.1f, %.1f) (initial builder died, stalled 15s)",
                                        adoptKey,
                                        rec.Pos[1],
                                        rec.Pos[3]
                                    ))
                                end
                            end
                        end
                    else
                        rec.AbandonedSinceTick = false
                        rec.AbandonedProgress = rec.Progress
                    end
                end
            end
        end
    end

    -- 3) REPAIR SECOND: damaged completed structures fill remaining slots
    --    (most heavily damaged first, deterministic coordinates on ties).
    local damagedList = {}
    for unit, rec in pairs(seen) do
        if not rec.BeingBuilt and rec.Hp < K.RepairHealthThreshold then
            table.insert(damagedList, { Unit = unit, Rec = rec })
        end
    end
    table.sort(damagedList, function(a, b)
        if a.Rec.Hp ~= b.Rec.Hp then
            return a.Rec.Hp < b.Rec.Hp
        end
        if a.Rec.Pos[1] ~= b.Rec.Pos[1] then
            return a.Rec.Pos[1] < b.Rec.Pos[1]
        end
        if a.Rec.Pos[3] ~= b.Rec.Pos[3] then
            return a.Rec.Pos[3] < b.Rec.Pos[3]
        end
        return (a.Unit.EntityId or 0) < (b.Unit.EntityId or 0)
    end)
    for index = 1, table.getn(damagedList) do
        local entry = damagedList[index]
        local unit = entry.Unit
        local rec = entry.Rec
        -- v33: a cold domain does not order repairs either; the damage stays in
        -- the structure snapshot and the job appears as soon as it is hot.
        if CanWorkDomain(domain) then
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

    -- 4) SHIELD RECHARGE LAST (see ScanMemory.CreateShieldJobs: the scan itself
    --    is at Lua 5.0's upvalue ceiling, so the phase lives on the table).
    ScanMemory.CreateShieldJobs(domain, seen)

    -- prune bookkeeping for units that left the snapshot
    for unit in pairs(domain.IgnoredStructures) do
        if seen[unit] == nil then
            domain.IgnoredStructures[unit] = nil
        end
    end

    domain.Structures = seen
    return seenCompletedByKey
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
            -- v38: "home" is the parking spot, not the bare centre.
            local spot = Park.SpotFor(domain, unit)
            if not spot then
                spot = GetDomainCenter(domain)
            end
            if spot then
                local issued, reason = TryIssueDomainMove(domain, unit, spot)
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
                Shield = job.ShieldRecharge and true or false,
                AdoptedUnfinished = job.AdoptedUnfinished and true or false,
                -- v47: the tier cascade is visible in the sync snapshot, so the
                -- panel and a game log can both say what the order is waiting for.
                TierSkip = job.TierSkip or 0,
                TierPhase = job.TierPhase or false,
                TierUpBp = job.TierUpBp or false,
                Pos = { job.Pos[1], job.Pos[2], job.Pos[3] },
            })
        end
        -- v64: workers that are not on the roster - temporary helpers.
        local helpers, counted = 0, {}
        for _, job in pairs(DomainJobs(domain)) do
            for unit in pairs(job.Workers) do
                if not counted[unit] and not domain.Members[unit] then
                    counted[unit] = true
                    helpers = helpers + 1
                end
            end
        end

        snapshot.Domains[tostring(id)] = {
            Id = id,
            Helpers = helpers,
            JobWorkers = domain.JobWorkersCount,
            JobWorkerCap = GetDomainWorkerOfferCap(domain),
            UnrebuiltStructures = CountUnrebuiltStructures(domain),
            PendingRebuilds = table.getn(DomainPendingRebuilds(domain)),
            -- v52: cells that once carried a finished building. A demolition
            -- drops its cell from this table, so the count is the cheapest proof
            -- that a suppressed cell is really forgotten.
            CompletedCells = domain.CompletedPositionsCount or 0,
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

-- Full pass for one domain: structure snapshot lookup (one engine read per
-- structure per pass, shared by every domain), then the strictly budgeted job
-- state machine in deterministic REBUILD -> ASSIST -> REPAIR order.
local function ProcessDomainJobsCycle(domain)
    -- Owner reclaims are detected from the reclaimer side before the snapshot is
    -- taken, so a structure that dies between two scans is already marked.
    Approval.ScanOwnerReclaims(domain.Owner)
    ScanMemory.CloseReclaimedRepairs(domain)

    local structures = CollectOwnerStructures(domain.Owner)
    local candidates = CollectDomainStructureCandidates(domain, structures)

    -- Builder focus (one GetFocusUnit per engineer of the owner) is only ever
    -- consulted for structures that are under construction, so an army with no
    -- construction in progress pays nothing for it.
    local builderFocus = false
    if candidates then
        for index = 1, table.getn(candidates) do
            if candidates[index].Snap.BeingBuilt then
                builderFocus = CollectOwnerBuilderFocus(domain.Owner)
                break
            end
        end
    end

    local seenCompletedByKey = ScanStructuresForDomain(domain, candidates, builderFocus)
    if seenCompletedByKey ~= false then
        UpdateDomainRebuildDrought(domain, seenCompletedByKey)
    end

    -- v33: a cold domain keeps scanning (so nothing is lost) but orders nothing.
    -- Existing workers are released when the domain is switched cold.
    if not CanWorkDomain(domain) then
        return
    end

    local budget = 0
    local tickBudget = GetEffectiveJobTickBudget(domain)
    local jobs = DomainJobs(domain)
    local rebuildJobs, assistJobs, repairJobs = {}, {}, {}
    for _, job in pairs(jobs) do
        if job.Kind == "rebuild" then
            table.insert(rebuildJobs, job)
        elseif job.Kind == "repair" then
            table.insert(repairJobs, job)
        else
            table.insert(assistJobs, job)
        end
    end
    local function jobLess(a, b)
        -- v64: shield recharges are free-time work: they sort after every real
        -- repair, so a dome never takes the last engineer from real damage.
        if (a.ShieldRecharge == true) ~= (b.ShieldRecharge == true) then
            return b.ShieldRecharge == true
        end
        if a.Pos[1] ~= b.Pos[1] then
            return a.Pos[1] < b.Pos[1]
        end
        if a.Pos[3] ~= b.Pos[3] then
            return a.Pos[3] < b.Pos[3]
        end
        return a.Key < b.Key
    end
    table.sort(rebuildJobs, jobLess)
    table.sort(assistJobs, jobLess)
    table.sort(repairJobs, jobLess)
    local function processList(list)
        for _, job in pairs(list) do
            if budget >= tickBudget then
                JobsMetrics.BudgetHits = JobsMetrics.BudgetHits + 1
                return false
            end
            budget = budget + 1
            ProcessJob(domain, job)
        end
        return true
    end
    if processList(rebuildJobs) then
        if processList(assistJobs) then
            processList(repairJobs)
        end
    end

    -- v38: everyone who is not on a job walks to the parking spot (a shield
    -- generator ring or the centre) instead of standing on the repaired building.
    Park.Tick(domain)
end

-- [DESYNC-TRACE] сводка прохода. Определена ниже ReadUnitPosition и
-- Moves.ReadQueue, чтобы читать позиции общим ридером: pcall-замыкание на юнита
-- аллоцировало бы функцию на каждую постройку каждый проход
-- (tests/test_memory_pressure.py это запрещает). Компараторы - поля таблицы по
-- той же причине.
function Trace.CompareUnit(a, b)
    return (a.EntityId or "") < (b.EntityId or "")
end

function Trace.MixState(piece)
    local index = 1
    while index <= string.len(piece) do
        Trace.StateHash = math.mod(
            Trace.StateHash * 33 + string.byte(piece, index),
            2147483647
        )
        index = index + 1
    end
    Trace.StateCount = Trace.StateCount + 1
end

--- Хеш действий мода за проход (Events/Hash) плюс хеш состояния, которое мод
--- видит. Если `sh` разошёлся, а `h` ещё нет — расхождение пришло ИЗВНЕ
--- приказов мода; если первым разошёлся `h` — мод сам заказал разное.
function Trace.EndPass(domains)
    Trace.StateHash = 5381
    Trace.StateCount = 0

    local list = domains or {}
    for index = 1, table.getn(list) do
        local domain = list[index]
        local members = domain.Members or {}
        local structures = domain.Structures or {}
        Trace.MixState(string.format("d=%d", domain.Id or 0))

        local units = {}
        for unit in pairs(members) do
            table.insert(units, unit)
        end
        table.sort(units, Trace.CompareUnit)
        for unitIndex = 1, table.getn(units) do
            local unit = units[unitIndex]
            local pos = ReadUnitPosition(unit)
            local queue = Moves.ReadQueue(unit)
            Trace.MixState(string.format(
                "u%s@%s/%s q%d",
                Trace.UnitId(unit),
                pos and Trace.Text(pos[1]) or "-",
                pos and Trace.Text(pos[3]) or "-",
                queue and table.getn(queue) or -1
            ))
        end

        local cells = {}
        for unit in pairs(structures) do
            table.insert(cells, unit)
        end
        table.sort(cells, Trace.CompareUnit)
        for cellIndex = 1, table.getn(cells) do
            local unit = cells[cellIndex]
            local rec = structures[unit] or {}
            Trace.MixState(string.format(
                "s%s hp%s p%s b%s",
                Trace.UnitId(unit),
                Trace.Text(rec.Hp),
                Trace.Text(rec.Progress),
                Trace.Text(rec.BeingBuilt)
            ))
        end
    end

    Trace.Passes = Trace.Passes + 1
    LOG(string.format(
        "[DESYNC-TRACE] trace-pass pass=%d tick=%d events=%d h=%d state=%d sh=%d",
        Trace.Pass,
        Trace.Tick(),
        Trace.Events,
        Trace.Hash,
        Trace.StateCount,
        Trace.StateHash
    ))

    return true
end

-- Domains are ordered by owner then id so that one army's domains stay
-- contiguous: its structure list is enumerated and snapshotted once per pass
-- no matter how the domains are spread over the slices.
local function CollectDomainList()
    local list = {}
    for _, domain in pairs(Domains) do
        table.insert(list, domain)
    end

    table.sort(list, function(a, b)
        local ownerA = a.Owner or 0
        local ownerB = b.Owner or 0
        if ownerA ~= ownerB then
            return ownerA < ownerB
        end
        return a.Id < b.Id
    end)

    return list
end

local function SplitDomainChunks(domains)
    local chunks = {}
    local total = table.getn(domains)
    for index = 1, K.RosterSliceCount do
        chunks[index] = {}
    end
    if total == 0 then
        return chunks
    end

    for index = 1, total do
        -- Spread domains evenly over the slices without ever putting more than
        -- one extra domain in an early slice.
        local slot = math.floor((index - 1) * K.RosterSliceCount / total) + 1
        if slot > K.RosterSliceCount then
            slot = K.RosterSliceCount
        end
        table.insert(chunks[slot], domains[index])
    end

    return chunks
end

-- The per-pass plan shared by every slice of one scan pass.
local function BeginRosterCycle()
    JobsTickCounter = JobsTickCounter + 1
    Trace.StartPass(JobsTickCounter)
    Approval.Bridge()
    Approval.Prune()
    Approval.PrunePositions()
    Approval.PruneCancelled()
    local domains = CollectDomainList()

    return {
        Domains = domains,
        Chunks = SplitDomainChunks(domains),
    }
end

-- Runs one slice of a scan pass. Every domain is still revisited exactly once
-- per pass (5 s), but the pass itself is spread over RosterSliceCount engine
-- ticks so no single Sim frame ever absorbs the whole base.
function RosterTickSlice(sliceIndex)
    if sliceIndex <= 0 or RosterCycle == false then
        RosterCycle = BeginRosterCycle()
        RosterCycle.Memo = NewMemo()
        Moves.Prune()
    end

    Cascade.WatchUpgrades()

    -- The pass memo is owned by the cycle, so blueprints, categories, engineer
    -- lists and the structure snapshot are read once for the whole pass.
    Memo = RosterCycle.Memo
    MemoDepth = 1

    local chunk = RosterCycle.Chunks[sliceIndex + 1] or false
    if chunk and table.getn(chunk) > 0 then
        -- Positions and builder focus are cheap and re-read per slice so
        -- ordering decisions stay current.
        MemoResetVolatile()
        for index = 1, table.getn(chunk) do
            local domain = chunk[index]
            if Domains[domain.Id] == domain then
                -- One domain can never block the other domains of the pass.
                local ok, err = pcall(function()
                    if PruneStaleMembersFor(domain) then
                        PublishStaff(domain)
                    end
                    AutoRecruitForDomain(domain)
                    ProcessDomainJobsCycle(domain)
                end)
                if not ok and ReportScanError then
                    local oom = RosterWatch.IsOom(err)
                    pcall(ReportScanError,
                        oom and "out of memory" or ("domain " .. tostring(domain.Id) .. " scan"),
                        err)
                    if RosterWatch.OomPaused then
                        break
                    end
                end
            end
        end
    end

    if RosterWatch.OomPaused then
        Memo = false
        MemoDepth = 0
        return
    end

    if sliceIndex >= K.RosterSliceCount - 1 then
        JobsMetrics.Scans = JobsMetrics.Scans + 1
        ProcessPendingHomeMoves()
        FlushJobsPublish()
        -- [DESYNC-TRACE] one comparable digest per pass (5 s) on both clients.
        Trace.EndPass(RosterCycle.Domains)
        RosterCycle = false
    end

    Memo = false
    MemoDepth = 0
end

function JobsTick()
    -- Full synchronous pass: every domain in a single call (used by tests and
    -- by one-shot callers such as Create).
    local opened = MemoOpen()
    JobsTickCounter = JobsTickCounter + 1
    Trace.StartPass(JobsTickCounter)
    Approval.Bridge()
    Approval.Prune()
    Approval.PrunePositions()
    Approval.PruneCancelled()
    local domains = {}
    if next(Domains) ~= nil then
        domains = CollectDomainList()
        for index = 1, table.getn(domains) do
            ProcessDomainJobsCycle(domains[index])
        end
        JobsMetrics.Scans = JobsMetrics.Scans + 1
        ProcessPendingHomeMoves()
    end
    FlushJobsPublish()
    Trace.EndPass(domains)
    MemoClose(opened)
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
                    -- [DESYNC-FIX Z5] `<=` отдавал выбор последнему в порядке
                    -- GetListOfUnits: две закладки на одном расстоянии от клика
                    -- выбирались по-разному на разных клиентах. Полный порядок:
                    -- ближе, затем EntityId.
                    local better = dist < bestDist
                    if not better and dist == bestDist and best ~= false then
                        better = CompareEntityOrder(
                            unit.EntityId,
                            pos,
                            best.EntityId,
                            ReadUnitPosition(best)
                        ) < 0
                    end
                    if better then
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
    if domain.JobWorkersCount >= GetDomainWorkerOfferCap(domain) then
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

    if job.WorkerCount >= GetMaxWorkersForJob(job) then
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
    if type(domain) ~= "table" then
        return
    end

    domain.PendingRebuilds = {}
    domain.RebuildDroughtStartTick = false
    domain.RebuildDroughtBonus = 0
    domain.LastLoggedWorkerCap = K.JobWorkerCap
    if type(domain.Jobs) ~= "table" then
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
            Approval.BridgeClose(domain, job, "released")
        end
    end
    domain.JobWorkersCount = 0
    JobsDirty = true
end

-- E5: an owner demolition must also drop the rebuild job already standing in
-- the recovery list for that cell. The intent record stops the job from placing
-- a new foundation, so without this it would sit in the list forever - exactly
-- the "still holds it in the list to restore" the player sees after Ctrl+K.
--- Bounded log for a cell another domain already rebuilds. Lives here so the
--- scan keeps its Lua 5.0 upvalue budget.
function ScanMemory.NoteCrossDomainSkip(domain, rec, position, claimedBy)
    JobsMetrics.CrossDomainRebuildSkips = (JobsMetrics.CrossDomainRebuildSkips or 0) + 1
    if ScanNoticesLogged >= K.ScanNoticeLogLimit then
        return
    end

    ScanNoticesLogged = ScanNoticesLogged + 1
    LOG(string.format(
        "Supreme Commander Domain E4: not rebuilding %s at (%.1f, %.1f) in domain %d - domain %d already rebuilds that cell",
        tostring(rec.Bp or "structure"),
        position[1],
        position[3],
        domain.Id,
        claimedBy
    ))
end

function ScanMemory.CloseReclaimedRepairs(domain)
    local doomed = {}
    for _, job in pairs(DomainJobs(domain)) do
        if job.Kind == "repair" and job.Target and Approval.IsOwnerReclaiming(job.Target) then
            table.insert(doomed, job)
        end
    end
    table.sort(doomed, function(a, b)
        return a.Key < b.Key
    end)
    for index = 1, table.getn(doomed) do
        FinishJob(domain, doomed[index], "owner is reclaiming it", true)
    end
end

function ScanMemory.CloseRebuildAt(domain, key)
    local jobs = DomainJobs(domain)
    if next(jobs) == nil then
        return 0
    end

    local doomed = {}
    for _, job in pairs(jobs) do
        if job.Kind == "rebuild" and PositionKey(job.Pos) == key then
            table.insert(doomed, job)
        end
    end

    for index = 1, table.getn(doomed) do
        FinishJob(domain, doomed[index], "owner demolition", true)
    end

    return table.getn(doomed)
end

function GetJobsMetrics()
    return JobsMetrics
end

function GetJobsSnapshot()
    return BuildJobsSnapshot()
end

--- v55: read-only verdict of the in-place upgrade rule - "may this building become
--- that blueprint?". Used by the tests, and the answer a game log reader needs when
--- a building refuses to climb.
function GetUpgradeVerdict(structure, fromBp, target)
    return Cascade.UpgradeAllowed(structure, fromBp, target)
end

--- v38: read-only view of the parking plan - who stands where and why. Used by
--- the tests and handy when reading a game log.
function GetParkingSnapshot()
    local snapshot = { Domains = {} }
    for id, domain in pairs(Domains) do
        local ranks = Park.Ranks(domain)
        local members = {}
        for index = 1, ranks.Count do
            local unit = ranks.Order[index]
            local spot = Park.Spot(domain, unit)
            table.insert(members, {
                Id = unit.EntityId or 0,
                Spot = spot and { spot[1], spot[2], spot[3] } or false,
            })
        end
        snapshot.Domains[tostring(id)] = {
            Id = id,
            Shields = table.getn(Park.Shields(domain)),
            Members = members,
        }
    end

    return snapshot
end

--- v67: read-only view of the long-lived bookkeeping tables and of the OOM
--- guard. Used by the memory-pressure tests, and useful when a game log has to
--- say whether a leak or a heap pause was involved.
function GetMemoryFootprint()
    local autoExcluded = 0
    for _, domain in pairs(Domains) do
        for _ in pairs(domain.AutoExcluded or {}) do
            autoExcluded = autoExcluded + 1
        end
    end
    local clearedPass = 0
    for _ in pairs(Approval.ClearedPass or {}) do
        clearedPass = clearedPass + 1
    end
    local trackedMoves = 0
    for _ in pairs(Moves.ByUnit) do
        trackedMoves = trackedMoves + 1
    end
    local journal = 0
    for _ in pairs(ModBuildJournal) do
        journal = journal + 1
    end

    return {
        OomPaused = RosterWatch.OomPaused,
        OomPauseUntil = RosterWatch.OomPauseUntil,
        OomPauseClock = RosterWatch.OomPauseClock,
        AutoExcluded = autoExcluded,
        ClearedPass = clearedPass,
        TrackedMoves = trackedMoves,
        Journal = journal,
    }
end

--- v74: read-only view of the [DESYNC-TRACE] counters, and one traced event from
--- outside the scan. Used by the trace tests and by a manual reproduction: the
--- numbers of a pass are what a log comparison compares.
function GetTraceState()
    return {
        Tick = Trace.Tick(),
        TickSource = Trace.TickSource,
        Pass = Trace.Pass,
        Events = Trace.Events,
        Hash = Trace.Hash,
        Lines = Trace.Lines,
        LineCap = Trace.LineCap,
        Passes = Trace.Passes,
        Hashed = Trace.Hashed,
        Capped = Trace.Capped,
        StateHash = Trace.StateHash,
        StateCount = Trace.StateCount,
    }
end

function TraceNote(kind, unit, target, note)
    return Trace.Note(kind, unit, target, note)
end
