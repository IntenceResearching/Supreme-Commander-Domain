-- Localisation for the Supreme Commander Domain panel.
--
-- English is the source language: every key has an English string, and the
-- panel keeps working when this module cannot be loaded (it falls back to its
-- own English defaults). Russian lives here as a full translation, so both
-- languages are edited in one place and one cannot silently fall behind.
--
-- The panel speaks the language the game itself is set to: FAF localises the
-- whole interface from `__language` ("us" for English, "ru" for Russian, and so
-- on), and the panel reads the same value, so a Russian game gets a Russian
-- panel without the player doing anything. Only two translations exist here, so
-- every other game language falls back to English.
--
-- The "Lang" button is an override for the rare case the player wants the panel
-- in the other language than the rest of the game: the first press pins the
-- other language, the second one goes back to following the game. Whatever is
-- pinned is stored in the client preferences and survives a restart.
local Locale = {}

-- v45: the panel has no language switch any more. It speaks the language the
-- game is set to, the way every other part of the interface does; a stored
-- "pinned" language from v41-v43 is ignored, so a player who once pressed the
-- button does not keep a panel in the other language for good.
Locale.Language = "en"    -- the language actually used, always "en" or "ru"

Locale.Strings = {
    en = {
        -- Short on purpose: folded, the panel is 166 px wide and the stock
        -- title bar cannot clip a long caption, so it would run past the frame.
        title = "SC Domains",
        draw = "Create Domain",
        appoint = "Appoint Engineers",
        remove = "Delete",
        view = "View: %s",
        activity = "Change Activity",
        reach = "Reach: %s",
        reachSmall = "small (1x)",
        reachMedium = "medium (2x)",
        reachLarge = "large (4x)",
        reachAll = "whole map",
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
        auto = "auto",

        -- v42 hover help: one entry per control the cursor can rest on.
        tipDraw = "Drag a rectangle on the map to mark a new zone. A new zone starts cold: a thin pale frame and no Assist sign; it only remembers what gets destroyed - press Change Activity and click it to make it hire and rebuild.",
        tipAppoint = "Select engineers first, then press this and click a zone: they join its staff and the zone starts working. Clicking an appointed engineer inside the zone again releases it.",
        tipRemove = "Click a zone to delete it. Its engineers are released, nothing inside is demolished and the map itself is never touched.",
        tipView = "Cycles what is drawn on the map: every zone, none, only the zone under the cursor, only your own zones, only your own zone under the cursor.",
        tipActivity = "Click a zone to switch it cold or hot. A cold zone only remembers destroyed buildings and waits; a hot zone (heavy frame, Assist sign) hires engineers, repairs damage and rebuilds on its own. Numbers: engineers at work / auto-recruit target, yellow while helpers are in.",
        tipReach = "How far from its zones engineers may be taken: small, medium or large (the zone plus 1, 2 or 4 of its sizes around it), or the whole map. Only your own zones; engineers already on a zone stay. The outline shows the limit.",
        tipLanguage = "By default the panel is in the language the game itself is set to. Press once to pin the other language, press again to follow the game again; the choice is remembered for the next game.",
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
    },
    ru = {
        title = "Домены",
        draw = "Создать домен",
        appoint = "Назначить инженеров",
        remove = "Удалить",
        view = "Вид: %s",
        activity = "Активность",
        reach = "Радиус: %s",
        reachSmall = "малый (1x)",
        reachMedium = "средний (2x)",
        reachLarge = "большой (4x)",
        reachAll = "вся карта",
        language = "Язык: %s",
        viewAll = "все",
        viewNone = "нет",
        viewHover = "курсор",
        viewOwn = "свои",
        viewOwnHover = "свои+курсор",
        summary = "%d доменов | %d инж | рем %d восст %d | недостр %d",
        unstaffed = " | %d без инж.",
        above = " | %d выше",
        below = " | +%d ниже",
        empty = "доменов нет: нажмите «Создать домен» и растяните прямоугольник",
        row = "%d: инж %d рем %d восст %d недостр %d раб %d/%d",
        queued = " в очереди %d",
        owner = "[%d] ",
        noScan = "нет данных скана",
        jobs = "задач %d | готово %d | отказов %d | ошибок %d",
        auto = "авто",

        -- v42: подсказки при наведении.
        tipDraw = "Растяните прямоугольник на карте — появится новый домен. Новый домен холодный: тонкая бледная рамка без знака Ассиста, он только запоминает разрушенное. Нажмите «Активность» и кликните по нему, чтобы он начал нанимать и восстанавливать.",
        tipAppoint = "Сначала выделите инженеров, затем нажмите эту кнопку и кликните по домену: они войдут в его штат, и домен начнёт работать. Повторный клик по назначенному инженеру внутри домена освобождает его.",
        tipRemove = "Кликните по домену, чтобы удалить его. Инженеры освобождаются, постройки внутри не сносятся, карта не меняется.",
        tipView = "Переключает, что рисуется на карте: все домены, ни одного, только домен под курсором, только свои, только свой под курсором.",
        tipActivity = "Кликните по домену, чтобы сделать его холодным или горячим. Холодный только помнит разрушенное и ждёт; горячий (жирная рамка, знак Ассиста) сам нанимает инженеров, чинит и восстанавливает. Цифры: инженеров в деле / максимум автонабора; жёлтые, пока помогают временные.",
        tipReach = "Как далеко от домена можно забирать инженеров: малый, средний или большой (сам домен плюс 1, 2 или 4 его размера вокруг) или вся карта. Действует только на ваши домены; уже стоящие инженеры остаются. Рамка показывает границу.",
        tipLanguage = "По умолчанию панель на том же языке, что и вся игра. Одно нажатие фиксирует другой язык, второе — снова следовать за игрой; выбор запоминается до следующей игры.",
        tipSummaryTitle = "Итого по доменам",
        tipSummaryBody = "Сколько доменов в списке, сколько инженеров в штате, задачи ремонта и восстановления, недостроенные здания и сколько строк прокручено за пределы окна.",
        tipJobsTitle = "Движок задач",
        tipJobsBody = "Что сделал последний скан: сколько задач выдано инженерам, сколько завершено, сколько кандидатов отклонено и сколько приказов не прошло.",
        rowHelpTitle = "Домен №%d",
        rowHelpBody = "инженеров %d | ремонт %d восст. %d помощь %d | рабочих %d/%d | недостроено %d.",
        rowHelpHot = "Горячий: сам нанимает, чинит и восстанавливает.",
        rowHelpCold = "Холодный: только помнит разрушенное, пока вы не назначите инженеров.",
        rowHelpNoStaff = "Инженеров нет: зону никто не чинит.",
        rowHelpIdle = "Сейчас дел нет.",
        rowHelpPending = "Часть заявок на восстановление стоит в очереди.",
    },
}

--- The language the game itself is localised with, mapped onto the two the
--- panel ships: Russian stays Russian, everything else is English.
function Locale.GameLanguage()
    local code = false

    -- `__language` is the code FAF localises its whole interface with ("us" for
    -- English, "ru" for Russian, "de", "fr", ...). userInit.lua sets it from the
    -- preferences at start-up and the engine sets it for the sim.
    pcall(function()
        code = __language
    end)

    if type(code) ~= "string" or string.len(code) == 0 then
        pcall(function()
            code = GetPreference("options_overrides.language", "")
        end)
    end

    if type(code) ~= "string" then
        return "en"
    end

    if string.lower(code) == "ru" then
        return "ru"
    end

    return "en"
end

--- English first, then the key itself: a missing translation shows readable
--- English instead of an empty button.
function Locale.Text(key)
    if type(key) ~= "string" then
        return ""
    end

    local table_ = Locale.Strings[Locale.Language]
    if type(table_) == "table" and type(table_[key]) == "string" then
        return table_[key]
    end

    local fallback = Locale.Strings.en[key]
    if type(fallback) == "string" then
        return fallback
    end

    return key
end

--- Settles the language once, at load time: the game's own language, nothing
--- else. The Text function reads it, so no further call is needed.
function Locale.Initialise()
    Locale.Language = Locale.GameLanguage()
    return Locale.Language
end

Locale.Initialise()

-- FA's import() hands back the module ENVIRONMENT, not the value a chunk
-- returns: everything a file defines at top level is what the importer sees.
-- The table is therefore published in the environment as well - that is the one
-- the panel reads in the game - while `return Locale` keeps the same object for
-- the tests and for any importer that does follow the returned value (v44).
DomainLocale = Locale

return Locale
