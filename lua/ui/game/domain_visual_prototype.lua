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

-- v41: the panel speaks English and Russian. The strings live in a separate
-- module next to this file (lua/ui/game/domain_locale.lua); it is found through
-- the active mod list, because the mod folder is named after the release uid
-- and changes with every Vault update. A missing module is not an error: the
-- English defaults below keep the panel usable.
local LocaleModule = false
local LocaleModuleWarned = false

--- Strips trailing slashes. A mod "location" already ends with one, and the
--- doubled slash it used to produce made FA's import fail to find the file.
local function NormaliseModPath(path)
    local text = tostring(path or "")
    while string.len(text) > 1 and string.sub(text, string.len(text)) == "/" do
        text = string.sub(text, 1, string.len(text) - 1)
    end
    return text
end

--- Reads the language table out of whatever import() produced.
---
--- FA's import returns the module ENVIRONMENT, so the table the locale file
--- publishes as `DomainLocale` is read from there first; importers that follow
--- the returned value (tests, future builds) hand the table itself over, which
--- the second branch accepts. Every field read sits inside a pcall: when import
--- fails it can hand back a table backed by the strict global environment, and
--- an unguarded read off it used to raise "access to nonexistent global
--- variable" - that took the whole panel down (v41-v43: one bare button, no
--- labels) and crashed the game on the panel's X.
local function ModuleLocale(module)
    if type(module) ~= "table" then
        return false
    end

    local probed, published = pcall(function()
        return module.DomainLocale
    end)
    if probed and type(published) == "table" then
        local ok, textFunction = pcall(function()
            return published.Text
        end)
        if ok and type(textFunction) == "function" then
            return published
        end
    end

    local ok, textFunction = pcall(function()
        return module.Text
    end)
    if ok and type(textFunction) == "function" then
        return module
    end

    return false
end

local function TryLocaleModule(path)
    local loaded, module = pcall(import, path)
    if not loaded then
        return false
    end

    return ModuleLocale(module)
end

local function LoadDomainLocale(force)
    if LocaleModule then
        return LocaleModule
    end
    if not force then
        return LocaleModule
    end

    local paths = {}
    local ok, mods = pcall(function()
        return __active_mods
    end)
    if ok and type(mods) == "table" then
        for _, activeMod in pairs(mods) do
            local uid = string.lower(tostring(activeMod.uid or ""))
            -- FA runs Lua 5.0: no # length operator (use string.len).
            if uid:sub(1, string.len("supreme_commander_domain")) == "supreme_commander_domain" then
                table.insert(
                    paths,
                    NormaliseModPath(activeMod.location) .. "/lua/ui/game/domain_locale.lua"
                )
            end
        end
    end

    -- The install folder is fixed by the release archive, so the module is found
    -- even when the active mod list does not expose the mount point.
    table.insert(paths, "/mods/faf-base-domains/lua/ui/game/domain_locale.lua")
    table.insert(paths, "/lua/ui/game/domain_locale.lua")

    for index = 1, table.getn(paths) do
        local module = TryLocaleModule(paths[index])
        if module then
            LocaleModule = module
            return LocaleModule
        end
    end

    if not LocaleModuleWarned then
        LocaleModuleWarned = true
        WARN(
            "Supreme Commander Domain E2: the language module was not found at "
            .. table.concat(paths, ", ")
            .. "; the panel stays in English"
        )
    end

    return LocaleModule
end

-- English fallback, used only when the locale module cannot be loaded. It is a
-- copy of the English table on purpose: a broken install shows readable English
-- labels instead of raw keys or empty buttons.
local DefaultStrings = {
    title = "SC Domains",
    draw = "Create Domain",
    appoint = "Appoint Engineers",
    remove = "Delete",
    view = "View: %s",
    activity = "Change Activity",
    language = "Lang: %s",
    viewAll = "all",
    viewNone = "none",
    viewHover = "cursor",
    viewOwn = "own",
    viewOwnHover = "own cursor",
    summary = "%d domains | %d eng | rep %d reb %d | unbuilt %d",
    unstaffed = " | %d unstaffed",
    above = " | %d above",
    below = " | +%d below",
    empty = "no domains yet - press Create Domain, then drag two corners",
    row = "#%d  eng %d  rep %d  reb %d  unbuilt %d  wrk %d/%d",
    queued = " queued %d",
    owner = "[%d] ",
    noScan = "no scan data yet",
    jobs = "jobs %d | done %d | rejects %d | errors %d",
    tipDraw = "Drag a rectangle on the map to mark a new zone. A new zone starts cold: a thin pale frame and no Assist sign; it only remembers what gets destroyed - press Change Activity and click it to make it hire and rebuild.",
    tipAppoint = "Select engineers first, then press this and click a zone: they join its staff and the zone starts working. Clicking an appointed engineer inside the zone again releases it.",
    tipRemove = "Click a zone to delete it. Its engineers are released, nothing inside is demolished and the map itself is never touched.",
    tipView = "Cycles what is drawn on the map: every zone, none, only the zone under the cursor, only your own zones, only your own zone under the cursor.",
    layout = "Icons",
    layoutToText = "Text layout",
    tipLayout = "Switches the panel between the text buttons and a compact column of icons: + create, - delete, A appoint engineers (yellow), the eye sets what is drawn, C/H changes activity (C yellow cold, H red hot), T goes back to text. The choice is remembered.",
    tipActivity = "Click a zone to switch it cold or hot. A cold zone only remembers destroyed buildings and waits; a hot zone (heavy frame, Assist sign) hires engineers, repairs damage and rebuilds on its own. Numbers: engineers at work / auto-recruit target, yellow while helpers are in.",
    tipLanguage = "Switches the panel between English and Russian. The choice is remembered for the next game.",
    tipSummaryTitle = "Zone totals",
    tipSummaryBody = "Zones listed, engineers on staff, repair and rebuild jobs, unbuilt structures, and how many rows are scrolled out of sight.",
    tipJobsTitle = "Job engine",
    tipJobsBody = "What the last scan did: jobs handed to engineers, jobs finished, candidates rejected and orders that failed.",
    rowHelpTitle = "Zone #%d",
    rowHelpBody = "engineers %d | repair %d rebuild %d assist %d | workers %d/%d | unbuilt %d.",
    rowHelpHot = "Hot: it hires, repairs and rebuilds on its own.",
    rowHelpCold = "Cold: it only remembers destroyed buildings until you appoint engineers.",
    rowHelpNoStaff = "No engineers: nobody will repair this zone.",
    rowHelpIdle = "Nothing to do right now.",
    rowHelpPending = "Some rebuild requests are queued.",
}

local K = {}
K.RectangleVertexCount = 4
K.MinimumRectangleSideLength = 1
K.MinimumRectangleArea = 16
K.MinimumClickMovementSquared = 16
K.PreviewThickness = 0.35

-- v22 visual style: a Supreme Commander HUD reads as thin, dim outlines with
-- thick bright corner brackets and small edge ticks - not as one uniform box.
-- Everything here is a screen-space LineShape (UI_DrawLine), so the look is
-- detail-level driven: many domains fall back to a cheaper rendering instead of
-- flooding the frame with draw calls.
-- v64: hot and cold differ in weight as well as in colour.
local Thickness = {
    Hot = { Outline = 0.22, Bracket = 0.60, Tick = 0.36 },
    Cold = { Outline = 0.08, Bracket = 0.26, Tick = 0.16 },
}
K.BracketFraction = 0.22  -- bracket length as a share of the edge
K.TickLength = 2.4  -- tick length in metres (points inward)
-- How far a cold domain's border is washed towards white.
K.ColdOutlineWhiten = 0.75
K.ColdBracketWhiten = 0.80
K.ColdHighlightWhiten = 0.90
K.OutlineDimFactor = 0.20  -- multiplier applied to the army colour
K.HighlightMix = 0.55  -- mix towards white when hovered
K.PulsePeriodSeconds = 2.4  -- one centre -> corner -> centre cycle (v66)
K.PulseBandFraction = 0.2  -- max length of the travelling pulse band, in edge fraction
K.DetailFullLimit = 12  -- up to this many domains: brackets + ticks
K.DetailBracketLimit = 40  -- up to this many: brackets only, then outline
K.AnimateEveryFrames = 2  -- pulsing is throttled, not per-frame work

-- FAF's Lua runtime does not expose math.huge; this generous limit also rejects infinities.
K.MaximumFiniteInput = 1000000000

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
local PanelScrollThumb = false   -- v61: the thumb, false until the panel exists
local PanelSummary = false
local PanelJobsLine = false
local PanelRows = {}
local PanelActions = {}
local PanelCollapsed = false
local PanelExpandedHeight = false
-- v35: the list scrolls, so a base with fifteen or thirty domains is a list the
-- player can read instead of a wall of "+N below" with no way to reach the rest.
-- v61: and it no longer resizes the window on top of that: the viewport is fixed
-- (the size the player gave it), the overflow is the scrollbar's business.
local PanelScroll = 0             -- index of the first visible row minus one
local PanelRenderedCapacity = 0   -- rows painted last time (resize watch)
local PanelRenderedCount = -1     -- domains painted last time (follow the end)
K.PanelWheelStep = 3  -- rows per mouse wheel notch
K.PanelWheelNotchLimit = 4  -- one event never scrolls more than this
K.WheelNotchRotation = 120  -- FAF reports one notch as +/-120
local DomainState = {}       -- domain id -> merged upsert/staff/jobs state
-- Empty means "the first jobs snapshot has not arrived yet"; the panel then
-- shows the localized placeholder (see RenderPanel). The numbers are kept, not
-- the formatted line, so switching the language re-formats the line too.
local JobsSummaryArgs = false
local DrawButton = false
local DeleteButton = false
local ViewButton = false
local StaffButton = false
local ActivityButton = false
-- Remembered expanded width: folding shrinks the window down to the button
-- column, unfolding restores what the player had (v41).
local PanelExpandedWidth = false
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
-- right of and below all three (expanded since v45; the title-bar close button
-- still folds it to the button column). The preference id gains a suffix because
-- a stored v19-v26 position would otherwise win over the new default; the panel
-- stays freely draggable and remembers where it is put.
local PanelPreferenceId = "supreme_commander_domain_panel_v3"
K.PanelDefaultLeft = 200
K.PanelDefaultTop = 124
K.PanelDefaultRight = 800
K.PanelDefaultBottom = 464
K.PanelRowHeight = 15
K.PanelRowFontSize = 11
K.PanelRowLimit = 32
-- v41 layout: the action buttons stand in one vertical column at the left edge
-- of the panel and the domain list fills the column on the right, so a long
-- button name gets a wide button instead of squeezing six names into one row.
-- Every text control is clipped to its column (see the text fitting helpers).
local PanelLayout = {
    ButtonWidth = 150,      -- wide enough for "Create Domain (draw)"
    ButtonHeight = 26,
    ButtonGap = 6,
    ButtonFontSize = 11,    -- label size; shrinks down to ButtonMinFontSize
    ButtonMinFontSize = 8,
    ButtonCount = 5,        -- draw, appoint, delete, view, activity (the layout switch is in the title bar)
    Padding = 8,            -- inner margin of the panel on every side
    ListGap = 10,           -- gap between the button column and the list
    ListMinWidth = 300,     -- the list never gets narrower than this
    RowsTop = 2 * K.PanelRowHeight + 8,   -- two header lines above the rows
    -- v61: console-style scrollbar on the right edge of the list.
    ScrollbarWidth = 3,
    ScrollbarMinHeight = 12,
}
-- The chrome is not ours: it comes from FA's own window class
-- (lua/maui/window.lua). The title group is 30 px tall from the window top, the
-- bottom corner/border is 8 px (`_cornerSize`), and the side borders are 5 px
-- each (`_borderSize`). The client group - where every button, header line and
-- row lives - is therefore 38 px shorter and 10 px narrower than the window.
--
-- Both numbers are declared before the folded size below, because a folded panel
-- is exactly the button column plus the chrome around it, and getting either one
-- wrong hangs the last button outside the frame (v59: height, v60: width).
K.PanelWindowChrome = 40  -- 30 (title) + 8 (bottom border) + 2 slack
K.PanelWindowChromeWidth = 5 + 5  -- left border + right border
-- Folded panel: only the button column, so a collapsed panel is a clean vertical
-- bar instead of an empty box.
--
-- v59: the folded height includes the window chrome. Without it the last button
-- (Activity) hung outside the window's bottom edge - the field screenshot from
-- the collapsed panel showed it half past the frame, because the five buttons
-- need Padding * 2 + 5 * ButtonHeight + 4 * ButtonGap of client height, which is
-- PanelWindowChrome shorter than the window itself.
--
-- v60: the same for the width. The client group is 10 px narrower than the
-- window, so a folded window built from the button column alone was 10 px too
-- narrow for it: the column needs 166 px of client width and got 156, which put
-- the right 2 px of every button on the frame border (the left padding read 13 px
-- against 3 px on the right).
local PanelButtonColumnWidth = PanelLayout.Padding * 2 + PanelLayout.ButtonWidth
-- v69: two panel layouts over the same buttons, handlers and tooltips. "text" is
-- the labelled column; "icons" is a narrow column of square glyph buttons, in
-- the order + (create), - (delete), A (appoint engineers, yellow), eye (view),
-- C/H (change activity: cold yellow, hot red), T (back to text). The choice is
-- kept in the client preferences. The file sits close to Lua 5.0's local limit,
-- so the state lives in these tables instead of new top-level locals.
local Layout = {
    Icons = false,
    Button = false,            -- the layout switch, created with the other buttons
    IconSize = 36,
    IconGap = 6,
    IconCount = 5,
    IconFontSize = 20,
    IconYellow = "ffffd800",
    IconRed = "ffff3b30",
    ViewGlyphs = { all = "O", none = "_", own = "/", hover = "^", ownHover = "/^" },
    PreferenceId = "supreme_commander_domain_layout",
    -- v69: the view button shows an eye drawn as a texture in the mod folder
    -- (textures/domain). The glyph table is the fallback when the file is missing.
    EyeFiles = {
        all = "eye_all", none = "eye_none", own = "eye_own",
        hover = "eye_hover", ownHover = "eye_own_hover",
    },
    EyeSize = 30,
    ModPath = false,
}

-- The mod folder comes from the active mod list (found by uid prefix, like the
-- hook does). Returns false when it cannot be found; the glyph fallback is used.
function Layout.FindModPath()
    if Layout.ModPath ~= false then
        return Layout.ModPath
    end
    local found = false
    pcall(function()
        for _, activeMod in pairs(__active_mods or {}) do
            local uid = string.lower(activeMod.uid or "")
            local prefix = "supreme_commander_domain"
            if string.sub(uid, 1, string.len(prefix)) == prefix then
                found = activeMod.location
                return
            end
        end
    end)
    Layout.ModPath = found
    return found
end

function Layout.EyeTexture(mode)
    local name = Layout.EyeFiles[mode or "all"] or Layout.EyeFiles.all
    local base = Layout.FindModPath()
    if not base then
        return false
    end
    return base .. "/textures/domain/" .. name .. ".png"
end

-- v71: the icon layout is one horizontal row across the top of the panel and
-- the list sits under it. BlockWidth is the button block in either layout;
-- Column is the left block that pushes the list right (text layout only);
-- Top is the header height above the list (icon layout only).
function Layout.BlockWidth()
    if Layout.Icons then
        return PanelLayout.Padding * 2 + Layout.IconCount * Layout.IconSize
            + (Layout.IconCount - 1) * Layout.IconGap
    end

    return PanelButtonColumnWidth
end

function Layout.Column()
    if Layout.Icons then
        return 0
    end

    return PanelButtonColumnWidth
end

function Layout.Top()
    if Layout.Icons then
        return Layout.ButtonsHeight() + PanelLayout.Padding * 2
    end

    return 0
end

function Layout.RowsTop()
    return PanelLayout.RowsTop + Layout.Top()
end

-- v73: where the list starts. Text layout: right of the button column. Icon
-- layout: under the row, at the same padding as the row itself.
function Layout.ListLeft()
    if Layout.Icons then
        return PanelLayout.Padding
    end

    return Layout.Column() + PanelLayout.ListGap
end

-- v72: the icon layout draws pictures, not letters. A file name is looked up
-- in textures/domain (PNG); a path that starts with "/" is a stock game texture
-- (the Assist order button). Returns false when the picture cannot be shown, so
-- the caller can fall back to the letter.
function Layout.SetGlyph(button, slot, texture, size)
    if not button then
        return false
    end
    if not texture then
        if button[slot] then
            pcall(function() button[slot]:Hide() end)
        end
        return false
    end

    local path = texture
    if string.sub(texture, 1, 1) ~= "/" then
        local base = Layout.FindModPath()
        if not base then
            return false
        end
        path = base .. "/textures/domain/" .. texture .. ".png"
    end

    local ok = pcall(function()
        if not button[slot] then
            button[slot] = Bitmap(button)
            button[slot]:DisableHitTest()
        end
        LayoutHelpers.SetDimensions(button[slot], size, size)
        button[slot]:SetTexture(path)
        if slot == "glyph" then
            LayoutHelpers.AtCenterIn(button[slot], button, 0, 0)
        end
        button[slot]:Show()
    end)
    return ok
end

function Layout.HideGlyphs(buttons)
    for index = 1, table.getn(buttons) do
        local button = buttons[index]
        if button then
            for _, slot in ipairs({ "glyph", "coldGlyph", "hotGlyph" }) do
                if button[slot] then
                    pcall(function() button[slot]:Hide() end)
                end
            end
        end
    end
end

function Layout.ButtonsHeight()
    if Layout.Icons then
        return Layout.IconSize
    end
    return PanelLayout.ButtonCount * PanelLayout.ButtonHeight
        + (PanelLayout.ButtonCount - 1) * PanelLayout.ButtonGap
end

-- Folded size: the button column plus the window chrome (see the notes above).
function Layout.CollapsedWidth()
    return K.PanelWindowChromeWidth + Layout.BlockWidth()
end

function Layout.CollapsedHeight()
    return K.PanelWindowChrome + PanelLayout.Padding * 2 + Layout.ButtonsHeight()
end

function Layout.MinimumHeight()
    return Layout.CollapsedHeight()
end

function Layout.MinimumWidth()
    if Layout.Icons then
        -- The row needs the block; the list under it needs its own minimum.
        return math.max(Layout.CollapsedWidth(), K.PanelWindowChromeWidth + PanelLayout.ListGap + PanelLayout.ListMinWidth)
    end

    return Layout.CollapsedWidth() + PanelLayout.ListGap + PanelLayout.ListMinWidth
end

function Layout.FontSize()
    if Layout.Icons then
        return Layout.IconFontSize
    end
    return PanelLayout.ButtonFontSize
end

function Layout.LabelBudget()
    if Layout.Icons then
        return Layout.IconSize - 4
    end
    return PanelLayout.ButtonWidth - 10
end

function Layout.Read()
    local ok, stored = pcall(function()
        return GetPreference(Layout.PreferenceId)
    end)
    Layout.Icons = ok and stored == "icons"
end

function Layout.Save()
    pcall(function()
        SetPreference(Layout.PreferenceId, Layout.Icons and "icons" or "text")
    end)
end

-- Gate: the panel and the zone borders exist only while the player can act.
-- Compute() is false during the start-of-match camera (input locked), any
-- non-interactive sequence (NIS) and before the world is playing. Refresh()
-- runs every frame and applies a change only once.
local Gate = {
    Open = true,
    OverlayHidden = false,     -- the game's own "hide interface" state
}

Layout.Read()

-- v21 view modes: which domains are drawn in the world at all. v28 adds the
-- two "own" modes, so one button now walks five states in this order:
--   "all"      - every synced domain the client may see (own + allies)
--   "none"     - no borders and no beacons, the panel stays untouched
--   "hover"    - only the domain whose walls contain the mouse cursor
--   "own"      - only the zones of the controlled army, allies excluded
--   "ownHover" - the same filter, but only the own zone under the cursor
local ViewModePreferenceId = "supreme_commander_domain_view"
local ViewModeOrder = { "all", "none", "hover", "own", "ownHover" }
-- Locale keys, not literals: the label follows the panel language.
local ViewModeLabels = {
    all = "viewAll",
    none = "viewNone",
    hover = "viewHover",
    own = "viewOwn",
    ownHover = "viewOwnHover",
}
local ViewMode = "all"
local PanelColorNormal = "ffe3e3e3"
local PanelColorDim = "ffb9b9b9"
local PanelColorWarn = "ffffd479"
local PanelColorAlarm = "ffff8a7a"
-- Our own backdrop: the stock window frame comes from skinnable textures, and
-- with some UI mods they are almost invisible, which left the panel as floating
-- text without edges. A thin cold frame plus a dark wash always reads as a
-- panel. v41 makes the wash genuinely semi-transparent (about 45%): the map
-- stays visible under the panel, but rows keep enough contrast to be read.
-- Faces of the panel buttons, as created: v51 keeps the "mode is on" state by
-- switching a button to its own active face instead of drawing over it.
local ButtonTextures = {}

local PanelFrameColor = "cc5e7c8c"
local PanelBackdropColor = "730b0f12"
K.PanelWindowAlpha = 0.6
-- v45 dropped the v41 "lit plate" - a painted rectangle that could be left
-- behind on buttons that were never refreshed through it. v51 brings the same
-- answer back without painting anything: FAF's Button already carries four
-- textures (normal / active / highlight / disabled), so the panel remembers the
-- faces it created every button with and switches the whole button to its own
-- "active" face while its mode is on. Nothing is drawn over the button, so
-- nothing can be left behind: the face goes back the moment the mode is off.
-- Hover help bubble: near-opaque (it is read, not looked through) with the same
-- cold frame colour as the panel.
local TooltipBackdropColor = "ee0b0f12"
local TooltipTitleColor = "fff6f0c8"

--- Panel text lookup. Everything the player reads goes through here, so a
--- language switch only has to refresh the labels. It never raises: the fallback
--- English table below is the safety net, and a missing translation shows the
--- key instead of an empty button.
local LocaleTextFunction = false

local function LocaleText(key)
    if type(key) ~= "string" then
        return ""
    end

    if not LocaleTextFunction then
        local module = LocaleModule
        if not module then
            module = LoadDomainLocale(true)
        end
        if type(module) == "table" then
            local probed, candidate = pcall(function()
                return module.Text
            end)
            if probed and type(candidate) == "function" then
                LocaleTextFunction = candidate
            end
        end
    end

    if LocaleTextFunction then
        local ok, text = pcall(LocaleTextFunction, key)
        if ok and type(text) == "string" and string.len(text) > 0 then
            return text
        end
    end

    local fallback = DefaultStrings[key]
    if type(fallback) == "string" then
        return fallback
    end

    return key
end

local function IsFiniteNumber(value)
    return type(value) == "number"
        and value == value
        and value >= -K.MaximumFiniteInput
        and value <= K.MaximumFiniteInput
end

-- ---------------------------------------------------------------------------
-- v41 text fitting.
--
-- A MAUI Text control sizes itself to its string: it has no idea how wide its
-- parent is, so a long label used to paint straight over the map and over the
-- neighbouring controls (the v38/v39 screenshots show it). Three helpers fix
-- that for good:
--   EstimateTextWidth  - byte walk that knows Cyrillic costs two bytes but one
--                        glyph, so Russian is not truncated twice as early;
--   TruncateToWidth    - cuts on glyph boundaries and appends "...";
--   ClipTextToColumn   - the engine-side guarantee: Text:SetClipToWidth makes
--                        the control paint only between its Left and Right, so
--                        even a wrong estimate cannot spill outside the column.
-- ---------------------------------------------------------------------------

--- Glyph count, not byte count: 0xC0..0xFF start a multi-byte glyph, 0x80..0xBF
--- continue one.
local function Utf8GlyphCount(text)
    if type(text) ~= "string" then
        return 0
    end

    local length = string.len(text)
    local count = 0
    for index = 1, length do
        local byte = string.byte(text, index)
        if byte < 128 then
            count = count + 1
        elseif byte >= 192 then
            count = count + 1
        end
    end

    return count
end

--- Width in pixels, good enough to decide "shrink" and "truncate" without a
--- font engine: the stock body font averages about half the point size per
--- Latin glyph and a little more per Cyrillic one.
local function EstimateTextWidth(text, size)
    if type(text) ~= "string" or not IsFiniteNumber(size) or size <= 0 then
        return 0
    end

    local width = 0
    local length = string.len(text)
    for index = 1, length do
        local byte = string.byte(text, index)
        if byte < 128 then
            width = width + size * 0.52
        elseif byte >= 192 then
            width = width + size * 0.62
        end
    end

    return math.floor(width)
end

--- Real advance width when the engine can measure it, our estimate otherwise.
--- TextAdvance is a MAUI Text method; older clients simply do not have it.
local function MeasureText(textControl, text, size)
    if textControl and type(textControl.TextAdvance) == "function" then
        local ok, advance = pcall(function()
            return textControl:TextAdvance()
        end)
        if ok and IsFiniteNumber(advance) and advance > 0 then
            return advance
        end
    end

    return EstimateTextWidth(text, size)
end

--- Cuts the string on a glyph boundary so the result fits `maxWidth` together
--- with the trailing "...".
local function TruncateToWidth(text, size, maxWidth)
    if type(text) ~= "string" then
        return ""
    end
    if not IsFiniteNumber(maxWidth) or maxWidth <= 0 then
        return ""
    end
    if EstimateTextWidth(text, size) <= maxWidth then
        return text
    end

    local suffix = "..."
    local budget = maxWidth - EstimateTextWidth(suffix, size)
    if budget <= 0 then
        return suffix
    end

    local length = string.len(text)
    local index = 1
    local cut = 0
    while index <= length do
        local byte = string.byte(text, index)
        local nextIndex = index + 1
        if byte >= 240 then
            nextIndex = index + 4
        elseif byte >= 224 then
            nextIndex = index + 3
        elseif byte >= 192 then
            nextIndex = index + 2
        end

        local candidate = string.sub(text, 1, nextIndex - 1)
        if EstimateTextWidth(candidate, size) > budget then
            break
        end

        cut = nextIndex - 1
        index = nextIndex
    end

    if cut <= 0 then
        return suffix
    end

    return string.sub(text, 1, cut) .. suffix
end

--- Engine-side clipping. SetClipToWidth derives the control width from
--- Right-Left and stops the text at that edge, so nothing can be painted outside
--- the column even when the estimate above is off.
local function ClipTextToColumn(textControl, width)
    -- A zero-width column means the list is folded away: leave the text alone
    -- instead of clipping it to nothing, so it is correct the moment the panel
    -- opens again.
    if not textControl or not IsFiniteNumber(width) or width <= 0 then
        return
    end

    pcall(function()
        if type(textControl.SetClipToWidth) == "function" then
            textControl:SetClipToWidth(true)
        end
        local left = textControl.Left()
        if IsFiniteNumber(left) then
            textControl.Right:Set(left + math.max(width, 0))
        end
    end)
end

--- One panel line: truncate to the column, then clip as a hard guarantee.
local function FitPanelText(textControl, text, size, width)
    if not textControl then
        return text
    end

    if not IsFiniteNumber(width) or width <= 0 then
        pcall(function()
            textControl:SetText(text)
        end)
        return text
    end

    local fitted = TruncateToWidth(text, size, width)
    pcall(function()
        textControl:SetText(fitted)
        if type(textControl.SetClipToWidth) == "function" then
            textControl:SetClipToWidth(true)
        end
    end)
    return fitted
end

local function IsValidPosition(position)
    return type(position) == "table"
        and IsFiniteNumber(position[1])
        and IsFiniteNumber(position[2])
        and IsFiniteNumber(position[3])
end

local function IsValidRectangle(polygon)
    if type(polygon) ~= "table" or table.getn(polygon) ~= K.RectangleVertexCount then
        return false
    end

    local count = K.RectangleVertexCount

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

-- v64: "n/f" under the centre of a zone - engineers it has at work (roster plus
-- temporary helpers) against the auto-recruit target. f turns yellow while
-- helpers are in. One label per world view, moved every frame.
local StaffLabels = {
    FontSize = 18,
    Font = "Arial Bold",
    Offset = 14,
    Color = "ffffffff",
    HelperColor = "ffffdc00",
}

function StaffLabels.Create(view)
    local group = Group(view, "Supreme Commander Domain staff label")
    group.Left:Set(0)
    group.Top:Set(0)
    LayoutHelpers.SetDimensions(group, 1, 1)
    group:DisableHitTest()

    local label = { View = view, Group = group, Hidden = true }
    for _, name in pairs({ "Count", "Target" }) do
        local text = UIUtil.CreateText(group, "", StaffLabels.FontSize, StaffLabels.Font, true)
        text:DisableHitTest()
        label[name] = text
    end
    LayoutHelpers.AtLeftTopIn(label.Count, group, 0, 0)
    LayoutHelpers.RightOf(label.Target, label.Count, 0)
    group:Hide()

    return label
end

function StaffLabels.Destroy(visual)
    for _, label in pairs(visual.Labels or {}) do
        pcall(function()
            label.Group:Destroy()
        end)
    end
    visual.Labels = {}
end

function StaffLabels.SetHidden(label, hidden)
    if label.Hidden == hidden then
        return
    end

    label.Hidden = hidden
    if hidden then
        label.Group:Hide()
    else
        label.Group:Show()
    end
end

function StaffLabels.Update(label, visual, state)
    local staff = state and state.Staff or visual.StaffCount or 0
    local helpers = state and state.Helpers or 0
    local count = staff + helpers
    -- v65: the numbers are always visible - a cold zone shows them too (the
    -- player asked for this twice). Only the Assist sign is a hot-zone thing.
    if visual.Hidden then
        StaffLabels.SetHidden(label, true)
        return
    end

    local view = label.View
    local point = view:Project(visual.Center)
    if point.x < 0 or point.y < 0 or point.x > view.Width() or point.y > view.Height() then
        StaffLabels.SetHidden(label, true)
        return
    end

    StaffLabels.SetHidden(label, false)
    local countText = string.format("%d/", count)
    local targetText = string.format("%d", visual.StaffTarget)
    local color = helpers > 0 and StaffLabels.HelperColor or StaffLabels.Color
    if label.CountText ~= countText then
        label.CountText = countText
        label.Count:SetText(countText)
    end
    if label.TargetText ~= targetText then
        label.TargetText = targetText
        label.Target:SetText(targetText)
    end
    if label.TargetColor ~= color then
        label.TargetColor = color
        label.Target:SetColor(color)
    end

    local width = label.Count.Width() + label.Target.Width()
    label.Group.Left:Set(view.Left() + point.x - width / 2)
    label.Group.Top:Set(view.Top() + point.y + LayoutHelpers.ScaleNumber(StaffLabels.Offset))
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

    -- v67: the corner brackets and edge ticks are created as separate world
    -- controls, not part of visual.Shapes. Leaving them behind on every upsert
    -- leaked line shapes (and their lazyvar bindings) into the UI for the rest
    -- of the match.
    for _, bracket in pairs(visual.Brackets or {}) do
        if bracket then
            pcall(function()
                bracket:Destroy()
            end)
        end
    end

    for _, comet in pairs(visual.Comets or {}) do
        if comet and comet.shape then
            pcall(function()
                comet.shape:Destroy()
            end)
        end
    end

    if visual.Marker then
        pcall(function()
            visual.Marker:Destroy()
        end)
    end

    StaffLabels.Destroy(visual)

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
    for _, comet in pairs(visual.Comets or {}) do
        SetControlHidden(comet.shape, hidden)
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

    -- v64: the travelling bands brighten with the rest of the frame.
    local cometColor = highlighted and "ffffffff" or colors.Pulse
    for _, comet in pairs(visual.Comets or {}) do
        pcall(function()
            comet.shape.Color = cometColor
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
            UniformScale = 0.22,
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
            Outline = MixColor(hex, K.ColdOutlineWhiten, true),
            Bracket = MixColor(hex, K.ColdBracketWhiten, true),
            Highlight = MixColor(hex, K.ColdHighlightWhiten, true),
        }
    end

    return {
        Outline = MixColor(hex, K.OutlineDimFactor, false),
        Bracket = hex,
        Highlight = MixColor(hex, K.HighlightMix, true),
        Pulse = MixColor(hex, 0.6, true),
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

    if count <= K.DetailFullLimit then
        return "full"
    end
    if count <= K.DetailBracketLimit then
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
    local weight = visual.Cold and Thickness.Cold or Thickness.Hot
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
            PointAlong(fromPoint, toPoint, K.BracketFraction),
            colors.Bracket,
            weight.Bracket
        )
        startBracket.BaseThickness = weight.Bracket
        table.insert(visual.Brackets, startBracket)

        local endBracket = CreateLine(
            worldView,
            PointAlong(toPoint, fromPoint, K.BracketFraction),
            toPoint,
            colors.Bracket,
            weight.Bracket
        )
        endBracket.BaseThickness = weight.Bracket
        table.insert(visual.Brackets, endBracket)

        if detail == "full" then
            local middle = PointAlong(fromPoint, toPoint, 0.5)
            local toCenterX = center[1] - middle[1]
            local toCenterZ = center[3] - middle[3]
            local lengthSq = toCenterX * toCenterX + toCenterZ * toCenterZ
            if lengthSq > 0.0001 then
                local scale = K.TickLength / math.sqrt(lengthSq)
                local tick = CreateLine(
                    worldView,
                    middle,
                    { middle[1] + toCenterX * scale, middle[2], middle[3] + toCenterZ * scale },
                    colors.Bracket,
                    weight.Tick
                )
                tick.BaseThickness = weight.Tick
                table.insert(visual.Brackets, tick)
            end
        end

        -- v66: a hot zone runs two bright pulse bands per edge, one toward
        -- each corner. Every band is born at the edge midpoint, runs out to
        -- the corner and dissolves into it; the phase is an edge fraction, so
        -- the long and short sides reach their corners in the same instant.
        -- The stub below is only the shape's birth state - AnimateVisuals
        -- drives it.
        if not visual.Cold then
            for _, dir in pairs({ -1, 1 }) do
                local comet = CreateLine(
                    worldView,
                    PointAlong(fromPoint, toPoint, 0.5),
                    PointAlong(fromPoint, toPoint, 0.5 + dir * 0.01),
                    colors.Pulse,
                    weight.Bracket * 1.1
                )
                table.insert(visual.Comets, { shape = comet, a = index, b = nextIndex, dir = dir })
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
        Comets = {},        -- v64: bright bands that sweep the perimeter of a hot zone
        Marker = false,
        Labels = {},
        StaffTarget = IsFiniteNumber(domain.StaffTarget) and domain.StaffTarget or 3,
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
                    (cold and Thickness.Cold or Thickness.Hot).Outline,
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

            local labelOk, label = pcall(StaffLabels.Create, view)
            if labelOk then
                table.insert(visual.Labels, label)
            else
                WARN("Supreme Commander Domain E2: could not create staff label: " .. tostring(label))
            end
        end
    end

    -- v64: the Assist sign means "this zone is hot"; a cold one has none.
    visual.Center = center
    if not cold then
        visual.Marker = CreateAssistMarker(center)
    end

    -- A domain that appears while "none"/"hover" is active must not flash on
    -- screen until the next re-apply.
    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    else
        SetVisualHidden(visual, ViewMode ~= "all" or not Gate.Open)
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
            Helpers = 0,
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

-- ---------------------------------------------------------------------------
-- v42 hover help.
--
-- Resting the cursor on anything in the panel for a moment explains exactly
-- what that control is: a button describes its mode, a list row describes that
-- zone (engineers, jobs, busy workers, what is missing). Everything is looked up
-- at show time through the locale, so both the language switch and a fresh sync
-- are picked up without rebuilding anything.
--
-- Own bubble instead of /lua/ui/game/tooltip.lua on purpose: the panel needs an
-- exact 1.5 s delay, a position of its own and text that follows the mod
-- language, and rows are plain Text controls that the stock tooltip cannot be
-- attached to without enabling hit tests on the whole list.
-- ---------------------------------------------------------------------------
local Tooltip = {
    Delay = 1.5,        -- seconds the cursor must rest before the bubble opens
    Width = 320,        -- text column of the bubble
    FontSize = 11,
    TitleFontSize = 12,
    LineHeight = 15,
    Padding = 8,
    Control = false,    -- control under the cursor
    Elapsed = 0,        -- seconds spent there
    Shown = false,
    Group = false,
    Backdrop = false,
    Lines = {},
}

--- Splits a paragraph into lines that fit `width`. Words are never cut: a word
--- longer than the column is truncated on its own line.
function Tooltip.Wrap(text, width, size)
    local lines = {}
    if type(text) ~= "string" or string.len(text) == 0 then
        return lines
    end
    if not IsFiniteNumber(width) or width <= 0 then
        return lines
    end

    local length = string.len(text)
    local start = 1
    local current = ""
    while start <= length do
        local space = string.find(text, " ", start, true)
        local word = ""
        if space then
            word = string.sub(text, start, space - 1)
            start = space + 1
        else
            word = string.sub(text, start, length)
            start = length + 1
        end

        if string.len(word) > 0 then
            local candidate = word
            if string.len(current) > 0 then
                candidate = current .. " " .. word
            end

            if string.len(current) > 0 and EstimateTextWidth(candidate, size) > width then
                table.insert(lines, current)
                current = word
            else
                current = candidate
            end

            if EstimateTextWidth(current, size) > width then
                current = TruncateToWidth(current, size, width)
            end
        end
    end

    if string.len(current) > 0 then
        table.insert(lines, current)
    end

    return lines
end

--- Hides the bubble and forgets the hovered control.
function Tooltip.Hide()
    Tooltip.Control = false
    Tooltip.Elapsed = 0
    Tooltip.Shown = false
    if Tooltip.Group then
        pcall(function()
            Tooltip.Group:Hide()
        end)
    end
end

--- The cursor entered a control: start counting. Nothing is shown yet.
function Tooltip.Begin(control)
    if not control then
        return
    end
    if Tooltip.Control == control then
        return
    end

    if Tooltip.Group then
        pcall(function()
            Tooltip.Group:Hide()
        end)
    end
    Tooltip.Control = control
    Tooltip.Elapsed = 0
    Tooltip.Shown = false
end

function Tooltip.End(control)
    if control and Tooltip.Control ~= control then
        return
    end
    Tooltip.Hide()
end

--- Called every frame by the decoration driver: this is the 1.5 s timer.
function Tooltip.Tick(delta)
    if not Tooltip.Control or Tooltip.Shown then
        return
    end
    if not IsFiniteNumber(delta) or delta <= 0 then
        return
    end

    Tooltip.Elapsed = Tooltip.Elapsed + delta
    if Tooltip.Elapsed >= Tooltip.Delay then
        Tooltip.Show(Tooltip.Control)
    end
end

--- Title and body of the hover help for one zone row.
function Tooltip.RowHelp(state)
    if type(state) ~= "table" or not IsFiniteNumber(state.Id) then
        return "", ""
    end

    local title = string.format(LocaleText("rowHelpTitle"), state.Id)
    local body = string.format(
        LocaleText("rowHelpBody"),
        state.Staff,
        state.Repair,
        state.Rebuild,
        state.Assist,
        state.Workers,
        state.Cap,
        state.Unbuilt
    )

    if state.Active then
        body = body .. " " .. LocaleText("rowHelpHot")
    else
        body = body .. " " .. LocaleText("rowHelpCold")
    end

    if state.Staff == 0 then
        body = body .. " " .. LocaleText("rowHelpNoStaff")
    elseif state.Repair == 0 and state.Rebuild == 0 and state.Assist == 0 and state.Unbuilt == 0 then
        body = body .. " " .. LocaleText("rowHelpIdle")
    end

    if state.Pending > 0 then
        body = body .. " " .. LocaleText("rowHelpPending")
    end

    return title, body
end

--- Opens the bubble for `control` now (normally reached from Tick).
function Tooltip.Show(control)
    if not control or not Panel then
        return
    end

    local client = false
    pcall(function()
        client = Panel.ClientGroup
    end)
    if not client then
        return
    end

    local title, body = "", ""
    local provider = control.TooltipProvider
    if type(provider) == "function" then
        local ok, first, second = pcall(provider)
        if ok then
            if type(first) == "string" then
                title = first
            end
            if type(second) == "string" then
                body = second
            end
        end
    end
    if string.len(title) == 0 and string.len(body) == 0 then
        return
    end

    local lines = {}
    if string.len(title) > 0 then
        table.insert(lines, {
            Text = TruncateToWidth(title, Tooltip.TitleFontSize, Tooltip.Width),
            Size = Tooltip.TitleFontSize,
        })
    end
    local wrapped = Tooltip.Wrap(body, Tooltip.Width, Tooltip.FontSize)
    for index = 1, table.getn(wrapped) do
        table.insert(lines, { Text = wrapped[index], Size = Tooltip.FontSize })
    end
    if table.getn(lines) == 0 then
        return
    end

    if not Tooltip.Group then
        local created = pcall(function()
            local group = Group(client, "Supreme Commander Domain hover help")
            group:DisableHitTest()
            LayoutHelpers.DepthOverParent(group, client, 20)

            local backdrop = Bitmap(group)
            backdrop:SetSolidColor(TooltipBackdropColor)
            backdrop:DisableHitTest()
            LayoutHelpers.FillParent(backdrop, group)

            Tooltip.Backdrop = backdrop
            Tooltip.Group = group
        end)
        if not created or not Tooltip.Group then
            Tooltip.Group = false
            return
        end
    end

    local textWidth = 0
    for index = 1, table.getn(lines) do
        local width = EstimateTextWidth(lines[index].Text, lines[index].Size)
        if width > textWidth then
            textWidth = width
        end
    end
    local bubbleWidth = textWidth + Tooltip.Padding * 2
    local bubbleHeight = table.getn(lines) * Tooltip.LineHeight + Tooltip.Padding * 2

    local anchorY = Tooltip.Padding
    if type(control.TooltipAnchorY) == "function" then
        local ok, value = pcall(control.TooltipAnchorY)
        if ok and IsFiniteNumber(value) then
            anchorY = value
        end
    end

    local clientWidth = 0
    local clientHeight = 0
    pcall(function()
        clientWidth = client.Width()
        clientHeight = client.Height()
    end)
    if not IsFiniteNumber(clientWidth) then
        clientWidth = 0
    end
    if not IsFiniteNumber(clientHeight) then
        clientHeight = 0
    end

    -- Right of the panel by default; flipped to its left side when the panel
    -- itself stands near the right edge of the screen.
    local offsetX = clientWidth + 6
    local screenRight = false
    local panelLeft = 0
    pcall(function()
        screenRight = GetFrame(0):Right()
        panelLeft = Panel.Left()
    end)
    if IsFiniteNumber(screenRight) and IsFiniteNumber(panelLeft)
        and panelLeft + offsetX + bubbleWidth > screenRight then
        offsetX = -bubbleWidth - 6
    end

    local offsetY = anchorY
    if clientHeight > 0 and offsetY + bubbleHeight > clientHeight - 4 then
        offsetY = clientHeight - bubbleHeight - 4
    end
    if offsetY < 4 then
        offsetY = 4
    end

    pcall(function()
        local left = client.Left() + offsetX
        local top = client.Top() + offsetY
        Tooltip.Group.Left:Set(left)
        Tooltip.Group.Top:Set(top)
        Tooltip.Group.Right:Set(left + bubbleWidth)
        Tooltip.Group.Bottom:Set(top + bubbleHeight)
        Tooltip.Group:Show()
    end)

    for index = 1, table.getn(lines) do
        local lineControl = Tooltip.Lines[index]
        if not lineControl then
            local ok, created = pcall(function()
                local text = UIUtil.CreateText(Tooltip.Group, "", Tooltip.FontSize, UIUtil.bodyFont, true)
                text:DisableHitTest()
                return text
            end)
            if ok and created then
                lineControl = created
                Tooltip.Lines[index] = lineControl
            end
        end

        if lineControl then
            pcall(function()
                lineControl:SetFont(UIUtil.bodyFont, lines[index].Size)
                lineControl:SetText(lines[index].Text)
                if lines[index].Size == Tooltip.TitleFontSize then
                    lineControl:SetColor(TooltipTitleColor)
                else
                    lineControl:SetColor(PanelColorNormal)
                end
                LayoutHelpers.AtLeftTopIn(
                    lineControl,
                    Tooltip.Group,
                    Tooltip.Padding,
                    Tooltip.Padding + (index - 1) * Tooltip.LineHeight
                )
                lineControl:Show()
            end)
        end
    end

    for index = table.getn(lines) + 1, table.getn(Tooltip.Lines) do
        local extra = Tooltip.Lines[index]
        if extra then
            pcall(function()
                extra:Hide()
            end)
        end
    end

    Tooltip.Shown = true
    Tooltip.Elapsed = 0
end

--- Attaches hover help to a control. The provider is evaluated when the bubble
--- opens, so the text is always current (state, language, view mode).
function Tooltip.Attach(control, provider, anchorY)
    if not control then
        return
    end

    control.TooltipProvider = provider
    control.TooltipAnchorY = anchorY

    -- Plain Text controls are created without a hit test; without it the cursor
    -- never enters them and no hover event exists.
    pcall(function()
        if type(control.EnableHitTest) == "function" then
            control:EnableHitTest()
        end
    end)

    if control.TooltipHooked then
        return
    end
    control.TooltipHooked = true

    local original = control.HandleEvent
    control.HandleEvent = function(self, event)
        if type(event) == "table" then
            if event.Type == "MouseEnter" then
                Tooltip.Begin(self)
            elseif event.Type == "MouseExit" then
                Tooltip.End(self)
            end
        end

        -- E-1: a native handler has type "cfunction", not "function", so the
        -- check is "is there a handler at all", never a type() comparison. A
        -- wrapper that skipped the stock handler would drop ButtonRelease (E-17).
        if original then
            return original(self, event)
        end

        return false
    end
end

--- Width of the list column: the client area minus the button column and the
--- inner margins. Every header line and every row is clipped to it.
local function GetPanelColumnWidth()
    if Panel and Panel.ClientGroup then
        local ok, width = pcall(function()
            return Panel.ClientGroup.Width()
        end)
        if ok and IsFiniteNumber(width) then
            return math.max(width - Layout.ListLeft() - PanelLayout.Padding, 0)
        end
    end

    return PanelLayout.ListMinWidth
end

--- Binds a panel text to the list column: the control's box follows the panel
--- width, so dragging the window narrower re-clips instead of leaving a stale
--- box behind (the truncation happens on the next render).
local function BindTextToColumn(textControl)
    if not textControl then
        return
    end

    pcall(function()
        if type(textControl.SetClipToWidth) == "function" then
            textControl:SetClipToWidth(true)
        end
        textControl.Right:Set(function()
            return textControl.Left() + GetPanelColumnWidth()
        end)
    end)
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

    row = UIUtil.CreateText(PanelRowsGroup, "", K.PanelRowFontSize, UIUtil.bodyFont, true)
    row:DisableHitTest()
    LayoutHelpers.AtLeftTopIn(row, PanelRowsGroup, 2, (index - 1) * K.PanelRowHeight)
    LayoutHelpers.DepthOverParent(row, PanelRowsGroup, 1)
    -- A row never paints past the list column, however long the numbers get.
    pcall(function()
        if type(row.SetClipToWidth) == "function" then
            row:SetClipToWidth(true)
        end
        row.Right:Set(function()
            return row.Left() + math.max(GetPanelColumnWidth() - 4, 0)
        end)
    end)
    row.IsPanelRow = true
    -- v42: the row explains its own zone. The provider reads row.DomainId, which
    -- RenderPanel keeps current, so no closure is rebuilt on every sync.
    Tooltip.Attach(
        row,
        function()
            return Tooltip.RowHelp(DomainState[row.DomainId])
        end,
        PanelLayout.RowsTop + (index - 1) * K.PanelRowHeight
    )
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
                    state.Helpers = Counter(domain.Helpers)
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

    JobsSummaryArgs = {
        Counter(metrics.Assigned),
        Counter(metrics.Completed),
        Counter(metrics.Rejects),
        Counter(metrics.Errors),
    }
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
        LocaleText("row"),
        state.Id,
        state.Staff,
        state.Repair,
        state.Rebuild,
        state.Unbuilt,
        state.Workers,
        state.Cap
    )

    if state.Pending > 0 then
        text = text .. string.format(LocaleText("queued"), state.Pending)
    end

    if showOwner and IsFiniteNumber(state.Owner) then
        text = string.format(LocaleText("owner"), state.Owner) .. text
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
--
-- v61: the list is a fixed viewport, like the console or the chat - it never
-- grows the window and never paints outside it. Two things are needed for that.
-- First, the height comes from the window itself, not from the rows group: the
-- group is a child of the client area and only follows it, so a frame in which
-- the client had not been recomputed used to hand the list the height it had
-- before the resize, and the extra rows painted straight over the map
-- (image-17.png: 22 rows over a 170 px client area). Second, while the panel is
-- folded the height is the expanded one, otherwise a folded group would report
-- every row as hidden and the summary would claim the list is empty.
local function GetPanelRowsHeight()
    if Panel and not PanelCollapsed then
        local ok, value = pcall(Panel.Height, Panel)
        if ok and IsFiniteNumber(value) and value > 0 then
            return math.max(
                value - K.PanelWindowChrome - Layout.RowsTop() - PanelLayout.Padding,
                0
            )
        end
    end

    local expanded = PanelExpandedHeight or (K.PanelDefaultBottom - K.PanelDefaultTop)
    return expanded - K.PanelWindowChrome - Layout.RowsTop() - PanelLayout.Padding
end




local function GetVisibleRowCount()
    local height = GetPanelRowsHeight()
    if height < K.PanelRowHeight then
        height = K.PanelRowHeight
    end

    local capacity = math.floor(height / K.PanelRowHeight)
    if capacity < 1 then
        capacity = 1
    end
    if capacity > K.PanelRowLimit then
        capacity = K.PanelRowLimit
    end
    return capacity
end

--- v61: the list scrolls, it does not grow. v35 grew the window on every new
--- domain ("панель растёт с каждой записью"), which made the panel climb down the
--- screen by itself and pushed the rows past the frame when the player had sized
--- the window by hand. Now the viewport is whatever the player made it, the rest
--- of the list is reached with the wheel (ScrollPanel) and the scrollbar thumb.
--- The "N above" / "+N below" counters stay in the summary line.
local function GetPanelScrollMax(count)
    local capacity = GetVisibleRowCount()
    local max = count - capacity
    if max < 0 then
        max = 0
    end
    return max
end

--- v61: the scrollbar thumb. It says "the list continues" without stealing a
--- column: a 3 px bar on the right edge of the list, sized by how much of the
--- list is visible and moved by the scroll position.
local function UpdatePanelScrollbar(count, capacity)
    local bar = PanelScrollThumb
    if not bar then
        return
    end

    local scrollMax = count - capacity
    local height = GetPanelRowsHeight()
    if PanelCollapsed or scrollMax <= 0 or height < PanelLayout.ScrollbarMinHeight then
        pcall(function()
            bar:Hide()
        end)
        return
    end

    local thumbHeight = math.floor(height * capacity / count)
    if thumbHeight < PanelLayout.ScrollbarMinHeight then
        thumbHeight = PanelLayout.ScrollbarMinHeight
    end
    if thumbHeight > height then
        thumbHeight = height
    end
    local travel = height - thumbHeight
    local offset = 0
    if travel > 0 then
        offset = math.floor(travel * PanelScroll / scrollMax)
    end

    pcall(function()
        local top = Panel.ClientGroup.Top() + Layout.RowsTop() + offset
        bar.Top:Set(top)
        bar.Bottom:Set(top + thumbHeight)
        bar:Show()
    end)
end

local function RenderPanel()
    local ids, showOthers = GetPanelDomainIds()
    local count = table.getn(ids)

    -- v61: no growth here any more. The window is the player's business (it is
    -- resizable and remembers its size), the list is the viewport inside it.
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

    local columnWidth = GetPanelColumnWidth()

    if PanelSummary then
        local summary = string.format(
            LocaleText("summary"),
            count,
            staffTotal,
            repairTotal,
            rebuildTotal,
            unbuiltTotal
        )
        if idleDomains > 0 then
            summary = summary .. string.format(LocaleText("unstaffed"), idleDomains)
        end
        local scrollMax = GetPanelScrollMax(count)
        local above = PanelScroll
        local below = scrollMax - PanelScroll
        if above > 0 then
            summary = summary .. string.format(LocaleText("above"), above)
        end
        if below > 0 then
            summary = summary .. string.format(LocaleText("below"), below)
        end
        -- v41: the line is truncated to the column and clipped, so a narrow
        -- panel shows "12 domains | 5 eng ..." instead of painting over the map.
        FitPanelText(PanelSummary, summary, K.PanelRowFontSize, columnWidth)
    end

    if PanelJobsLine then
        local jobsLine = LocaleText("noScan")
        if type(JobsSummaryArgs) == "table" then
            jobsLine = string.format(
                LocaleText("jobs"),
                JobsSummaryArgs[1],
                JobsSummaryArgs[2],
                JobsSummaryArgs[3],
                JobsSummaryArgs[4]
            )
        end
        FitPanelText(PanelJobsLine, jobsLine, K.PanelRowFontSize - 1, columnWidth)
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
            row.DomainId = false
            FitPanelText(row, LocaleText("empty"), K.PanelRowFontSize, columnWidth)
            row:SetColor(PanelColorDim)
            row:Show()
        end
        shown = 1
    else
        for index = 1, shown do
            local state = DomainState[ids[index + PanelScroll]]
            local row = GetPanelRow(index)
            if row then
                row.DomainId = state.Id
                FitPanelText(row, BuildRowText(state, showOthers), K.PanelRowFontSize, columnWidth)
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
    UpdatePanelScrollbar(count, capacity)
end

--- v61: the stock window is freely resizable and remembers the size it was
--- dragged to (lua/maui/window.lua saves it to the preference file), so the list
--- has to follow the frame the moment the player lets go of it. Without this hook
--- the painted row count was the one from the last sync, and the rows below the
--- new edge kept painting over the map.
local function HandlePanelResized()
    if not Panel or PanelCollapsed then
        return
    end

    local ok, height = pcall(Panel.Height, Panel)
    if ok and IsFiniteNumber(height) and height > Layout.MinimumHeight() then
        PanelExpandedHeight = height
    end
    local widthOk, width = pcall(Panel.Width, Panel)
    if widthOk and IsFiniteNumber(width) and width > Layout.MinimumWidth() then
        PanelExpandedWidth = width
    end

    RenderPanel()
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

    -- v41: folded, the panel is a clean vertical button bar. The two header
    -- lines and the list belong to the expanded panel, so they are hidden
    -- instead of being squeezed into 166 px.
    if PanelSummary then
        if PanelCollapsed then
            PanelSummary:Hide()
        else
            PanelSummary:Show()
        end
    end
    if PanelJobsLine then
        if PanelCollapsed then
            PanelJobsLine:Hide()
        else
            PanelJobsLine:Show()
        end
    end
    if PanelRowsGroup then
        if PanelCollapsed then
            PanelRowsGroup:Hide()
        else
            PanelRowsGroup:Show()
        end
    end

    if PanelCollapsed then
        Tooltip.Hide()
    end

    local expandedHeight = PanelExpandedHeight or (K.PanelDefaultBottom - K.PanelDefaultTop)
    local width = PanelExpandedWidth or Layout.MinimumWidth()
    if PanelCollapsed then
        width = Layout.CollapsedWidth()
        Panel.Bottom:Set(Panel.Top() + Layout.CollapsedHeight())
    else
        Panel.Bottom:Set(Panel.Top() + expandedHeight)
    end

    -- The width follows the state, so a folded panel does not sit on the map as
    -- an empty box the width of the list.
    pcall(function()
        Panel.Right:Set(Panel.Left() + width)
    end)
end

-- The window close button collapses the list instead of destroying the panel:
-- the three action buttons and the totals stay reachable, and the position is
-- never lost.
local function TogglePanelCollapsed()
    if not Panel then
        return
    end

    if not PanelCollapsed then
        PanelExpandedHeight = math.max(Panel.Height(), Layout.MinimumHeight())
        local widthOk, width = pcall(function()
            return Panel.Width()
        end)
        if widthOk and IsFiniteNumber(width) and width > Layout.MinimumWidth() then
            PanelExpandedWidth = width
        else
            PanelExpandedWidth = Layout.MinimumWidth()
        end
        PanelCollapsed = true
    else
        PanelCollapsed = false
    end

    ApplyCollapsedState()
    RenderPanel()
end

--- Label font family of a stock button. UIUtil keeps these as LazyVars, and
--- SetFont accepts a LazyVar, so it is passed straight through.
local function ButtonLabelFont()
    local family = UIUtil.buttonFont
    if family == nil then
        family = UIUtil.bodyFont
    end
    return family
end

--- Writes a label into a stock button and keeps it inside the button box:
--- shrink the point size first, truncate with "..." after that, and clip as the
--- last resort. Without this a translation or a long name simply painted over
--- the neighbouring button and over the map.
local function SetButtonLabel(button, text)
    if not button or not button.label then
        return
    end

    local label = button.label
    local available = Layout.LabelBudget()
    local size = Layout.FontSize()

    local function apply(candidate, pointSize)
        pcall(function()
            label:SetFont(ButtonLabelFont(), pointSize)
        end)
        pcall(function()
            label:SetText(candidate)
        end)
        return MeasureText(label, candidate, pointSize)
    end

    local width = apply(text, size)
    while width > available and size > PanelLayout.ButtonMinFontSize do
        size = size - 1
        width = apply(text, size)
    end

    if width > available then
        local fitted = text
        local budget = available
        local guard = 0
        while width > available and guard < 12 do
            budget = budget - size
            fitted = TruncateToWidth(text, size, budget)
            width = apply(fitted, size)
            guard = guard + 1
        end

        if width > available then
            ClipTextToColumn(label, available)
        end
    end
end

local function CreatePanelButton(parent, key, tipKey, row, onClick)
    local button = UIUtil.CreateButtonStd(parent, "/game/medium-btn/medium", "", PanelLayout.ButtonFontSize)
    LayoutHelpers.SetDimensions(button, PanelLayout.ButtonWidth, PanelLayout.ButtonHeight)
    LayoutHelpers.AtLeftTopIn(
        button,
        parent,
        PanelLayout.Padding,
        PanelLayout.Padding + (row - 1) * (PanelLayout.ButtonHeight + PanelLayout.ButtonGap)
    )
    LayoutHelpers.DepthOverParent(button, parent, 1)
    button.OnClick = onClick
    button.LocaleKey = key

    -- The faces this button was built with, so a lit state can be applied and
    -- taken off again without guessing texture names.
    ButtonTextures[button] = {
        Normal = button.mNormal,
        Active = button.mActive or button.mNormal,
        Highlight = button.mHighlight or button.mNormal,
        Disabled = button.mDisabled,
    }

    SetButtonLabel(button, LocaleText(key))

    -- v42: resting the cursor on a button explains that exact button. The
    -- provider is evaluated when the bubble opens, so the language switch and
    -- the current mode are always reflected.
    Tooltip.Attach(
        button,
        function()
            -- The title is whatever the button currently shows, so the bubble
            -- matches the label (including "Lang: RU" and "View: own cursor").
            local title = LocaleText(key)
            if Layout.Icons then
                if key == "view" then
                    title = string.format(LocaleText("view"), LocaleText(ViewModeLabels[ViewMode] or "viewAll"))
                elseif key == "layout" then
                    title = LocaleText("layoutToText")
                end
            elseif button.label and type(button.label.text) == "string"
                and string.len(button.label.text) > 0 then
                title = button.label.text
            end
            return title, LocaleText(tipKey)
        end,
        PanelLayout.Padding + (row - 1) * (PanelLayout.ButtonHeight + PanelLayout.ButtonGap)
    )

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

--- v51: shows the "this mode is on right now" state on a button by switching it
--- to its own active face. The label keeps naming the mode (no "ON" suffix): the
--- plate is the state, the label is the name.
local function SetButtonLit(button, lit)
    if not button then
        return
    end

    local faces = ButtonTextures[button]
    if not faces then
        return
    end

    if lit then
        local face = faces.Active or faces.Normal
        if type(button.SetNewTextures) == "function" then
            button:SetNewTextures(face, face, face, faces.Disabled)
        end
        if type(button.ApplyTextures) == "function" then
            button:ApplyTextures()
        elseif face and type(button.SetTexture) == "function" then
            button:SetTexture(face)
        end
        return
    end

    if type(button.SetNewTextures) == "function" then
        button:SetNewTextures(faces.Normal, faces.Active, faces.Highlight, faces.Disabled)
    end
    if type(button.ApplyTextures) == "function" then
        button:ApplyTextures()
    elseif faces.Normal and type(button.SetTexture) == "function" then
        button:SetTexture(faces.Normal)
    end
end

--- The four mode buttons light up while their mode is waiting for a click; the
--- view button lights up while the view is filtered at all, so "where did the
--- borders go" answers itself instead of hiding in the label.
local function RefreshModeButtons()
    SetButtonLit(DrawButton, CurrentMode == "draw")
    SetButtonLit(StaffButton, CurrentMode == "staff")
    SetButtonLit(DeleteButton, CurrentMode == "delete")
    SetButtonLit(ActivityButton, CurrentMode == "activity")
    SetButtonLit(ViewButton, ViewMode ~= "all")
end

--- Sets every button label. The label alone carries the state: the mode name is
--- the same in both states (no "ON" suffix), and the view button names the mode
--- it will switch to next. v45 dropped the glowing plate: it could not be taken
--- off the two buttons that were never refreshed through it. v51 replaced the
--- plate with the button's own active face (see SetButtonLit).
local function TintLabel(button, colour)
    if button and button.label then
        pcall(function()
            button.label:SetColor(colour)
        end)
    end
end

local function RefreshButtons()
    -- v69: colours are reset first, so leaving the icon layout clears them.
    TintLabel(DrawButton, "ffffffff")
    TintLabel(StaffButton, "ffffffff")
    TintLabel(DeleteButton, "ffffffff")
    TintLabel(ViewButton, "ffffffff")
    TintLabel(ActivityButton, "ffffffff")
    if Layout.Icons then
        -- v72: pictures. The label stays empty unless the picture is missing.
        SetButtonLabel(DrawButton, Layout.SetGlyph(DrawButton, "glyph", "icon_plus", 24) and "" or "+")
        SetButtonLabel(DeleteButton, Layout.SetGlyph(DeleteButton, "glyph", "icon_minus", 24) and "" or "-")
        -- v73: the Assist picture (yellow). The stock Guard order tile was a plain square.
        SetButtonLabel(StaffButton, Layout.SetGlyph(StaffButton, "glyph", "icon_assist", 24) and "" or "A")
        local texture = Layout.EyeTexture(ViewMode)
        if ViewButton and ViewButton.eye and texture then
            pcall(function()
                ViewButton.eye:SetTexture(texture)
                ViewButton.eye:Show()
            end)
            SetButtonLabel(ViewButton, "")
        else
            if ViewButton and ViewButton.eye then
                pcall(function() ViewButton.eye:Hide() end)
            end
            SetButtonLabel(ViewButton, Layout.ViewGlyphs[ViewMode] or "O")
        end
        -- C and H are two pictures side by side; they are placed by PlaceActivityGlyphs.
        local coldOk = Layout.SetGlyph(ActivityButton, "coldGlyph", "icon_cold", 16)
        local hotOk = Layout.SetGlyph(ActivityButton, "hotGlyph", "icon_hot", 16)
        SetButtonLabel(ActivityButton, (coldOk and hotOk) and "" or "C")
    else
        Layout.HideGlyphs({ DrawButton, StaffButton, DeleteButton, ViewButton, ActivityButton })
        if DrawButton then
            SetButtonLabel(DrawButton, LocaleText("draw"))
        end

        if StaffButton then
            SetButtonLabel(StaffButton, LocaleText("appoint"))
        end

        if DeleteButton then
            SetButtonLabel(DeleteButton, LocaleText("remove"))
        end

        if ActivityButton then
            SetButtonLabel(ActivityButton, LocaleText("activity"))
        end

        if ViewButton then
            if ViewButton.eye then
                pcall(function() ViewButton.eye:Hide() end)
            end
            local modeKey = ViewModeLabels[ViewMode] or "viewAll"
            SetButtonLabel(ViewButton, string.format(LocaleText("view"), LocaleText(modeKey)))
        end

    end

    -- One place for the "on" faces: every mode change, view cycle, language
    -- switch and finished drag already calls this.
    RefreshModeButtons()
end

function Layout.PlaceButtons()
    if not Panel or not Panel.ClientGroup then
        return
    end

    local client = Panel.ClientGroup
    local order = { DrawButton, StaffButton, DeleteButton, ViewButton, ActivityButton }
    if Layout.Icons then
        order = { DrawButton, DeleteButton, StaffButton, ViewButton, ActivityButton }
    end

    local width = PanelLayout.ButtonWidth
    local height = PanelLayout.ButtonHeight
    local pitch = PanelLayout.ButtonGap
    if Layout.Icons then
        width = Layout.IconSize
        height = Layout.IconSize
        pitch = Layout.IconGap
    end

    for index = 1, table.getn(order) do
        local button = order[index]
        if button then
            LayoutHelpers.SetDimensions(button, width, height)
            -- Icons run left to right along the top; text runs top to bottom.
            local step = Layout.Icons and (width + pitch) or (height + pitch)
            local x = PanelLayout.Padding
            local y = PanelLayout.Padding + (index - 1) * step
            if Layout.Icons then
                x = PanelLayout.Padding + (index - 1) * step
                y = PanelLayout.Padding
            end
            LayoutHelpers.AtLeftTopIn(button, client, x, y)
        end
    end

    Layout.PlaceActivityGlyphs()
end

-- Icon layout: "C" and "H" sit side by side in the activity icon. Text layout:
-- the stock label is centred again and the H control is hidden.
function Layout.PlaceActivityGlyphs()
    local button = ActivityButton
    if not button then
        return
    end

    pcall(function()
        if Layout.Icons then
            if button.coldGlyph then
                LayoutHelpers.AtLeftTopIn(button.coldGlyph, button, 3, 10)
            end
            if button.hotGlyph then
                LayoutHelpers.AtLeftTopIn(button.hotGlyph, button, 17, 10)
            end
        else
            if button.label then
                LayoutHelpers.AtCenterIn(button.label, button, 0, 0)
            end
            Layout.HideGlyphs({ button })
        end
    end)
end

-- The summary, the job line and the list follow the button column.
function Layout.Reanchor()
    if not Panel or not Panel.ClientGroup then
        return
    end

    local client = Panel.ClientGroup
    local left = Layout.ListLeft()
    if PanelSummary then
        LayoutHelpers.AtLeftTopIn(PanelSummary, client, left, 4 + Layout.Top())
    end
    if PanelJobsLine then
        LayoutHelpers.AtLeftTopIn(PanelJobsLine, client, left, 4 + K.PanelRowHeight + Layout.Top())
    end
    if PanelRowsGroup then
        LayoutHelpers.AtLeftTopIn(PanelRowsGroup, client, left, Layout.RowsTop())
    end
end

function Layout.Toggle()
    Layout.Icons = not Layout.Icons
    Layout.Save()

    if Panel then
        -- v73: the window keeps its width. The icon row needs less than the text
        -- column, so the list only gets wider; going back to text widens the
        -- window only when the text column would not fit.
        local needed = Layout.MinimumWidth()
        pcall(function()
            if not PanelCollapsed and Panel.Width() < needed then
                Panel.Right:Set(Panel.Left() + needed)
            end
        end)
        pcall(function()
            if not PanelCollapsed then
                PanelExpandedWidth = Panel.Width()
            end
        end)
        if type(Panel.SetMinimumResize) == "function" then
            pcall(function()
                Panel:SetMinimumResize(Layout.CollapsedWidth(), Layout.CollapsedHeight())
            end)
        end
    end

    Layout.Reanchor()
    Layout.PlaceButtons()
    RefreshButtons()
    ApplyCollapsedState()
    RenderPanel()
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
    if not Gate.Open then
        for _, visual in pairs(Visuals) do
            SetVisualHidden(visual, true)
            if ApplyVisualHighlight then
                ApplyVisualHighlight(visual, false)
            end
        end
        return
    end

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

-- Decoration pulse: a bright band travels along the boundary of a hot zone,
-- from every edge midpoint to both corners at once (v64). Throttled to every
-- other frame, and skipped entirely while nothing is drawn.
-- v67: one shared, argument-only updater for the pulse bands. Previously
-- AnimateVisuals allocated a fresh closure for every band on every frame
-- (8 bands per hot domain x 30 updates/s), churning the UI's Lua heap over
-- a long match. Lives in its own namespace (never inside Visuals, which is
-- iterated as domain id -> visual) and grouped in a table because this chunk
-- is near Lua 5.0's 200-local ceiling.
local Pulse = {}

function Pulse.UpdateComet(comet, polygon, lo, hi, color)
    local A = polygon[comet.a]
    local B = polygon[comet.b]
    comet.shape.Position1 = PointAlong(A, B, lo)
    comet.shape.Position2 = PointAlong(A, B, hi)
    comet.shape.Color = color
end

local function AnimateVisuals(delta)
    if not IsFiniteNumber(delta) or delta <= 0 then
        delta = 0.016
    end

    -- v42: the same frame tick drives the hover help delay (1.5 s).
    Tooltip.Tick(delta)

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

    -- v64: labels follow the camera, so they move every frame.
    for id, visual in pairs(Visuals) do
        for _, label in pairs(visual.Labels or {}) do
            local ok, err = pcall(StaffLabels.Update, label, visual, DomainState[id])
            if not ok and not StaffLabels.Warned then
                StaffLabels.Warned = true
                WARN("Supreme Commander Domain E2: could not update staff label: " .. tostring(err))
            end
        end
    end

    AnimationClock = AnimationClock + delta
    AnimationFrame = AnimationFrame + 1
    if math.mod(AnimationFrame, K.AnimateEveryFrames) ~= 0 then
        return
    end

    -- v66: the pulse is a bright band born at the midpoint of every edge that
    -- runs out to the corner and dissolves into it, then is born again at the
    -- centre. Two bands per edge diverge from the centre, one toward each
    -- corner; the band swells as it runs out and shrinks as it dissolves, so
    -- the centre is dark once the bands have passed. The phase is an edge
    -- fraction, which keeps all four edges synchronised regardless of length.
    -- A cold zone stays a still frame.
    local cycle = math.mod(AnimationClock / K.PulsePeriodSeconds, 1)
    local bandLength = K.PulseBandFraction * math.sin(3.14159265 * cycle)
    for _, visual in pairs(Visuals) do
        if not visual.Hidden and not visual.Cold then
            local comets = visual.Comets
            if comets then
                local color = visual.Highlighted and "ffffffff" or visual.Colors.Pulse
                for _, comet in pairs(comets) do
                    local A = visual.Polygon[comet.a]
                    local B = visual.Polygon[comet.b]
                    if A and B then
                        -- The head runs from the centre to the corner; the tail
                        -- trails behind it by the band length, which is nothing
                        -- at birth, swells to its maximum mid-run and shrinks
                        -- to nothing at the corner, so the band dissolves into
                        -- the corner instead of snapping back.
                        local head = 0.5 + comet.dir * 0.5 * cycle
                        local tail = head - comet.dir * bandLength
                        local lo = math.min(tail, head)
                        local hi = math.max(tail, head)
                        local ok, err = pcall(Pulse.UpdateComet, comet, visual.Polygon, lo, hi, color)
                        if not ok and not visual.PulseWarned then
                            visual.PulseWarned = true
                            WARN("Supreme Commander Domain E2: pulse update failed: " .. tostring(err))
                        end
                    end
                end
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
    if not Gate.Open then
        return false
    end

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
        K.PreviewThickness
    )
    table.insert(dragger.PreviewLines, shape)
end

local function DrawRectanglePreview(dragger, endPoint)
    local corners, width, height = GetRectangleCorners(dragger.StartPoint, endPoint)
    if not corners or width <= 0.01 or height <= 0.01 then
        DestroyPreviewLines(dragger)
        return
    end

    if table.getn(dragger.PreviewLines) ~= K.RectangleVertexCount then
        DestroyPreviewLines(dragger)
        for index = 1, K.RectangleVertexCount do
            local nextIndex = index + 1
            if nextIndex > K.RectangleVertexCount then
                nextIndex = 1
            end
            DrawPreviewSegment(dragger, corners[index], corners[nextIndex])
        end
        return
    end

    for index = 1, K.RectangleVertexCount do
        local nextIndex = index + 1
        if nextIndex > K.RectangleVertexCount then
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

    if width < K.MinimumRectangleSideLength or height < K.MinimumRectangleSideLength then
        return false, "Each rectangle side must be at least 1 map unit"
    end

    if width * height < K.MinimumRectangleArea then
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
                Args = { Polygon = polygon, Army = ReadFocusArmy() },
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
        if dx * dx + dy * dy > K.MinimumClickMovementSquared then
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
                        Args = { Position = position, Army = ReadFocusArmy() },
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
            Args = { Position = position, Army = ReadFocusArmy() },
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
            Args = { Position = position, Army = ReadFocusArmy() },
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

    local notches = math.floor(math.abs(rotation) / K.WheelNotchRotation)
    if notches < 1 then
        notches = 1
    end
    if notches > K.PanelWheelNotchLimit then
        notches = K.PanelWheelNotchLimit
    end

    local step = notches * K.PanelWheelStep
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
        K.PanelDefaultLeft,
        K.PanelDefaultTop,
        K.PanelDefaultBottom,
        K.PanelDefaultRight
    )
    if not ok or not panel then
        WARN("Supreme Commander Domain E2: could not create the domain panel: " .. tostring(panel))
        return false
    end

    Panel = panel
    -- Remember the width the window opens with, so folding down to the button
    -- column and unfolding again gives the player their panel back (v41).
    pcall(function()
        local width = Panel.Width()
        if IsFiniteNumber(width) and width > Layout.MinimumWidth() then
            PanelExpandedWidth = width
        end
    end)
    if type(Panel.SetWindowAlpha) == "function" then
        -- v41: the stock frame itself goes translucent, so the map shows through
        -- the window chrome. SetWindowAlpha walks the frame texture group only -
        -- the client group (buttons, rows) keeps full contrast, which is exactly
        -- what a readable translucent panel needs.
        Panel:SetWindowAlpha(K.PanelWindowAlpha)
    end
    if type(Panel.SetMinimumResize) == "function" then
        -- Folded, the panel is just the button column; expanding widens it.
        Panel:SetMinimumResize(Layout.CollapsedWidth(), Layout.CollapsedHeight())
    end

    -- The stock title is English; the panel title follows the chosen language.
    pcall(function()
        if type(Panel.SetTitle) == "function" then
            Panel:SetTitle(LocaleText("title"))
        end
    end)

    PanelExpandedHeight = math.max(Panel.Height(), Layout.MinimumHeight())
    -- v45: the panel opens expanded. It used to open as the button column only,
    -- and the first thing every player did was unfold it; the list, the totals
    -- and the buttons are what the panel is for. The close button still folds it
    -- back to the column, so a player who wants the map clear is one click away.
    PanelCollapsed = false

    Panel.OnClose = function(self)
        -- The stock close button used to be able to raise straight into the
        -- engine's OnRelease handler (v41-v43: a single failed text lookup).
        pcall(function()
            TogglePanelCollapsed()
        end)
    end

    Panel.OnMouseWheel = function(self, rotation)
        HandlePanelWheelRotation(rotation)
    end

    -- v61: the stock frame is resizable (lockSize = false) and remembers the size
    -- it was dragged to, so the list has to follow the frame the moment the player
    -- lets go of it. window.lua calls OnResize while dragging and OnResizeSet when
    -- the drag ends; without those hooks the painted row count stayed the one from
    -- the last sync and the extra rows kept painting over the map (image-17.png).
    Panel.OnResize = function(self)
        pcall(HandlePanelResized)
    end

    Panel.OnResizeSet = function(self)
        pcall(HandlePanelResized)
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
    -- v41: the two summary lines sit above the list column, not above the
    -- buttons: the button column owns the left edge of the panel. The offset is
    -- in client coordinates, so it uses the column width, not the folded window
    -- width (which also carries the side chrome since v60).
    local columnLeft = Layout.ListLeft()

    PanelSummary = UIUtil.CreateText(client, "", K.PanelRowFontSize, UIUtil.bodyFont, true)
    PanelSummary:DisableHitTest()
    LayoutHelpers.AtLeftTopIn(PanelSummary, client, columnLeft, 4 + Layout.Top())
    BindTextToColumn(PanelSummary)
    Tooltip.Attach(PanelSummary, function()
        return LocaleText("tipSummaryTitle"), LocaleText("tipSummaryBody")
    end, 4)

    PanelJobsLine = UIUtil.CreateText(client, "", K.PanelRowFontSize - 1, UIUtil.bodyFont, true)
    PanelJobsLine:DisableHitTest()
    PanelJobsLine:SetColor(PanelColorDim)
    LayoutHelpers.AtLeftTopIn(PanelJobsLine, client, columnLeft, 4 + K.PanelRowHeight + Layout.Top())
    BindTextToColumn(PanelJobsLine)
    Tooltip.Attach(PanelJobsLine, function()
        return LocaleText("tipJobsTitle"), LocaleText("tipJobsBody")
    end, 4 + K.PanelRowHeight)
end

local function CreatePanelRowsGroup(client)
    PanelRowsGroup = Group(client, "Supreme Commander Domain rows")
    LayoutHelpers.AtLeftTopIn(
        PanelRowsGroup,
        client,
        Layout.ListLeft(),
        Layout.RowsTop()
    )
    PanelRowsGroup:DisableHitTest()
    PanelRowsGroup.IsPanelRows = true
    PanelRowsGroup.Width:Set(function()
        return GetPanelColumnWidth()
    end)
    PanelRowsGroup.Height:Set(function()
        return math.max(client.Height() - Layout.RowsTop() - PanelLayout.Padding, 0)
    end)

    -- v61: created after the rows group, so it draws over the rows; it is the
    -- console-style cue that the list continues below (or above) the viewport.
    local ok, thumb = pcall(function()
        local bar = Bitmap(client)
        bar:SetSolidColor(PanelColorDim)
        bar:DisableHitTest()
        bar.Left:Set(function()
            return client.Left() + Layout.ListLeft()
                + math.max(GetPanelColumnWidth() - PanelLayout.ScrollbarWidth, 0)
        end)
        bar.Right:Set(function()
            return client.Left() + Layout.ListLeft()
                + math.max(GetPanelColumnWidth(), 0)
        end)
        bar:Hide()
        return bar
    end)
    if ok and thumb then
        PanelScrollThumb = thumb
    else
        PanelScrollThumb = false
    end
end

-- v72: the layout switch in the window title bar, the size of the close button,
-- to its left (before the pin). Three bars mean "switch the layout"; the picture
-- is the same in both layouts. Returns false when the title bar is not there.
function Layout.CreateTitleButton()
    if not Panel or not Panel.TitleGroup then
        return false
    end

    local ok, button = pcall(function()
        local base = Layout.FindModPath()
        local function face(state, stock)
            if base then
                return base .. "/textures/domain/layout_" .. state .. ".png"
            end
            return "/game/menu-btns/" .. stock .. "_btn_" .. state .. ".dds"
        end

        local b = UIUtil.CreateButtonStd(Panel.TitleGroup, "/game/medium-btn/medium", "", 14)
        b:SetNewTextures(face("up", "config"), face("down", "config"), face("over", "config"), face("up", "config"))
        b:ApplyTextures()

        local size = 24
        pcall(function()
            local closeWidth = Panel._closeBtn.Width()
            if IsFiniteNumber(closeWidth) and closeWidth > 0 then
                size = closeWidth
            end
        end)
        LayoutHelpers.SetDimensions(b, size, size)

        local neighbour = Panel._pinBtn or Panel._closeBtn
        if neighbour then
            LayoutHelpers.LeftOf(b, neighbour)
            LayoutHelpers.AtVerticalCenterIn(b, neighbour)
        else
            LayoutHelpers.AtRightTopIn(b, Panel.TitleGroup, 10, 5)
        end

        Layout.SetGlyph(b, "glyph", "icon_lines", math.floor(size * 0.6))
        b.OnClick = function(control)
            Layout.Toggle()
        end
        Tooltip.Attach(b, function()
            return LocaleText("layout"), LocaleText("tipLayout")
        end, 0)
        return b
    end)

    if not ok or not button then
        WARN("Supreme Commander Domain E2: could not create the layout switch in the title bar: " .. tostring(button))
        return false
    end
    return button
end

local function CreatePanelButtons(client)
    -- v41: one vertical column, widest label first. The names say what the
    -- button does: "Create Domain (draw)" and "Appoint Engineers".
    DrawButton = CreatePanelButton(client, "draw", "tipDraw", 1, function()
        ToggleCreateMode()
    end)
    -- v32: manual engineer assignment on top of the automatic roster: select
    -- engineers, press Appoint Engineers, click inside a domain. A second click
    -- on an appointed engineer in that domain releases it again.
    StaffButton = CreatePanelButton(client, "appoint", "tipAppoint", 2, function()
        ToggleStaffMode()
    end)
    DeleteButton = CreatePanelButton(client, "remove", "tipRemove", 3, function()
        ToggleDeleteMode()
    end)
    ViewButton = CreatePanelButton(client, "view", "tipView", 4, function()
        CycleViewMode()
    end)
    -- v33: cold <-> hot for the domain under the cursor. A cold domain only
    -- remembers what was destroyed; a hot one hires and rebuilds as before.
    ActivityButton = CreatePanelButton(client, "activity", "tipActivity", 5, function()
        ToggleActivityMode()
    end)
    -- v69: the icon shows both states of a zone at once - C (cold, yellow) and
    -- H (hot, red). It is a description of the function, not a state of the
    -- button: a click toggles the zone, the glyphs never change.
    pcall(function()
        ActivityButton.coldGlyph = Bitmap(ActivityButton)
        ActivityButton.coldGlyph:DisableHitTest()
        ActivityButton.coldGlyph:Hide()
        ActivityButton.hotGlyph = Bitmap(ActivityButton)
        ActivityButton.hotGlyph:DisableHitTest()
        ActivityButton.hotGlyph:Hide()
    end)
    -- v69: the eye texture sits on the view button; hidden in the text layout.
    pcall(function()
        ViewButton.eye = Bitmap(ViewButton)
        ViewButton.eye:DisableHitTest()
        LayoutHelpers.SetDimensions(ViewButton.eye, Layout.EyeSize, Layout.EyeSize)
        LayoutHelpers.AtCenterIn(ViewButton.eye, ViewButton, 0, 0)
        ViewButton.eye:Hide()
    end)
    -- v72: the switch between the text column and the icon row sits in the
    -- title bar, next to the close button.
    Layout.Button = Layout.CreateTitleButton()
    Layout.PlaceButtons()
end

local function EnsurePanelWidthFitsButtons()
    -- A saved panel position from an older release can be narrower than the
    -- button column plus the list, and CreateWindowStd restores that width.
    -- Widen it once, so no button and no row is clipped off the panel.
    local requiredWidth = PanelCollapsed and Layout.CollapsedWidth() or Layout.MinimumWidth()
    pcall(function()
        local ok, width = pcall(function()
            return Panel.Width()
        end)
        if ok and IsFiniteNumber(width) and width < requiredWidth then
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
        LayoutHelpers.AtLeftTopIn(control, parent)
        control:DisableHitTest()
        control.OnFrame = function(self, delta)
            -- One warning, not one per frame.
            pcall(Gate.Refresh)
            local ok, err = pcall(AnimateVisuals, delta)
            if not ok and not StaffLabels.FrameWarned then
                StaffLabels.FrameWarned = true
                WARN("Supreme Commander Domain E2: frame update failed: " .. tostring(err))
            end
        end
        -- v64: without this the engine never calls OnFrame.
        control:SetNeedsFrameUpdate(true)
        return control
    end)
    if frameOk then
        FrameDriver = driver
    else
        WARN("Supreme Commander Domain E2: decoration pulse is unavailable: " .. tostring(driver))
    end
end

--- Releases every panel reference. Rebuilding the UI and tearing it down share
--- this, and it keeps CreateButtons/OnUIDestroyed inside Lua 5.0's 32-upvalue
--- limit (they used to close over each button local individually).
local function ResetPanelState()
    PanelRows = {}
    PanelActions = {}
    PanelRowsGroup = false
    PanelScrollThumb = false
    PanelSummary = false
    PanelJobsLine = false
    PanelFrame = false
    PanelBackdrop = false
    PanelScroll = 0
    PanelRenderedCapacity = 0
    PanelRenderedCount = -1
    PanelExpandedWidth = Layout.MinimumWidth()
    DrawButton = false
    StaffButton = false
    DeleteButton = false
    ViewButton = false
    ActivityButton = false
    Layout.Button = false
end

--- Runs one panel-building step. Until v43 a single failing call aborted the
--- rest of the build, and the player was left with a window frame, one bare
--- button and no way to see why; now a broken step costs its own control and is
--- reported in the log, and everything after it still runs.
local function RunPanelStep(name, step)
    local ok, err = pcall(step)
    if not ok then
        WARN("Supreme Commander Domain E2: " .. name .. " failed: " .. tostring(err))
    end
    return ok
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

    ResetPanelState()
    CurrentMode = false

    if not CreatePanelWindow(parent) then
        return
    end

    local client = Panel.ClientGroup
    if not client then
        WARN("Supreme Commander Domain E2: domain panel has no client group")
        return
    end

    RunPanelStep("backdrop", function()
        CreatePanelBackdrop(client)
    end)
    RunPanelStep("headers", function()
        CreatePanelTexts(client)
    end)
    RunPanelStep("rows", function()
        CreatePanelRowsGroup(client)
    end)
    RunPanelStep("buttons", function()
        CreatePanelButtons(client)
    end)
    RunPanelStep("width", function()
        EnsurePanelWidthFitsButtons()
    end)
    RunPanelStep("frame driver", function()
        CreateDecorationDriver(parent)
    end)

    pcall(Gate.Refresh)
    Gate.ApplyPanel()
    RunPanelStep("labels", function()
        RefreshButtons()
    end)
    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
    end
    RunPanelStep("collapse", function()
        ApplyCollapsedState()
    end)
    RunPanelStep("list", function()
        RenderPanel()
    end)
end

function SetOverlayHidden(hidden)
    Tooltip.Hide()
    Gate.OverlayHidden = hidden and true or false

    if hidden then
        if ActiveDragger then
            CancelActiveDragger()
        end
        CurrentMode = false
        RefreshButtons()
    end

    Gate.ApplyPanel()
end

function Gate.Compute()
    local ok, open = pcall(function()
        if not WorldIsPlaying() then
            return false
        end

        if import("/lua/ui/game/gamemain.lua").IsNISMode() then
            return false
        end

        return not WorldViewManager.IsInputLocked()
    end)

    if not ok then
        -- Fail open: an unknown engine state must not hide the mod for a match.
        return true
    end

    return open and true or false
end

function Gate.ApplyPanel()
    if not Panel then
        return
    end

    if Gate.OverlayHidden or not Gate.Open then
        Panel:Hide()
    else
        Panel:Show()
    end
end

function Gate.Refresh()
    local open = Gate.Compute()
    if open == Gate.Open then
        return
    end

    Gate.Open = open
    if not open then
        Tooltip.Hide()
        if ActiveDragger then
            CancelActiveDragger()
        end
        CurrentMode = false
        RefreshButtons()
    end

    Gate.ApplyPanel()
    if ApplyVisualVisibility then
        ApplyVisualVisibility(LastCursorPosition)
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
    Tooltip.Hide()
    -- The bubble and backdrop are children of the client group, so destroying
    -- the window disposes of them; the references only have to be released.
    Tooltip.Group = false
    Tooltip.Backdrop = false
    Tooltip.Lines = {}
    -- The backdrop bitmaps are children of the client group, so destroying the
    -- window disposes of them; the references only have to be released.
    ResetPanelState()
    PanelCollapsed = false
    PanelExpandedHeight = false
    DomainState = {}
    JobsSummaryArgs = false
    LastCursorPosition = false
    LastCursorScreenX = false
    LastCursorScreenY = false
    AnimationClock = 0
    AnimationFrame = 0
end
