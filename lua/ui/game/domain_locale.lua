-- Localisation for the Supreme Commander Domain panel.
--
-- English is the source language: every key has an English string, and the
-- panel keeps working when this module cannot be loaded (it falls back to its
-- own English defaults). Russian lives here as a full translation, so both
-- languages are edited in one place and one cannot silently fall behind.
--
-- The chosen language is stored in the client preferences, so it survives a
-- restart. The panel owns a "Lang: EN / Язык: RU" button that cycles it.
local Locale = {}

Locale.PreferenceId = "supreme_commander_domain_language"
Locale.Languages = { "en", "ru" }
Locale.Language = "en"

Locale.Strings = {
    en = {
        -- Short on purpose: folded, the panel is 166 px wide and the stock
        -- title bar cannot clip a long caption, so it would run past the frame.
        title = "SC Domains",
        draw = "Create Domain (draw)",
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

        -- v42 hover help: one entry per control the cursor can rest on.
        tipDraw = "Drag a rectangle on the map to mark a new zone. A new zone starts cold: its frame is paler and it only remembers what gets destroyed - press Change Activity and click it to make it hire and rebuild.",
        tipAppoint = "Select engineers first, then press this and click a zone: they join its staff and the zone starts working. Clicking an appointed engineer inside the zone again releases it.",
        tipRemove = "Click a zone to delete it. Its engineers are released, nothing inside is demolished and the map itself is never touched.",
        tipView = "Cycles what is drawn on the map: every zone, none, only the zone under the cursor, only your own zones, only your own zone under the cursor.",
        tipActivity = "Click a zone to switch it cold or hot. A cold zone only remembers destroyed buildings and waits; a hot zone hires engineers, repairs damage and rebuilds on its own.",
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
    },
    ru = {
        title = "Домены",
        draw = "Создать домен",
        appoint = "Назначить инженеров",
        remove = "Удалить",
        view = "Вид: %s",
        activity = "Активность",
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

        -- v42: подсказки при наведении.
        tipDraw = "Растяните прямоугольник на карте — появится новый домен. Новый домен холодный: рамка светлее, и он только запоминает разрушенное. Нажмите «Активность» и кликните по нему, чтобы он начал нанимать и восстанавливать.",
        tipAppoint = "Сначала выделите инженеров, затем нажмите эту кнопку и кликните по домену: они войдут в его штат, и домен начнёт работать. Повторный клик по назначенному инженеру внутри домена освобождает его.",
        tipRemove = "Кликните по домену, чтобы удалить его. Инженеры освобождаются, постройки внутри не сносятся, карта не меняется.",
        tipView = "Переключает, что рисуется на карте: все домены, ни одного, только домен под курсором, только свои, только свой под курсором.",
        tipActivity = "Кликните по домену, чтобы сделать его холодным или горячим. Холодный только помнит разрушенное и ждёт; горячий сам нанимает инженеров, чинит и восстанавливает.",
        tipLanguage = "Переключает язык панели: английский или русский. Выбор запоминается до следующей игры.",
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

--- True when `code` is one of the languages this module actually ships.
function Locale.IsSupported(code)
    if type(code) ~= "string" then
        return false
    end

    local lowered = string.lower(code)
    for index = 1, table.getn(Locale.Languages) do
        if Locale.Languages[index] == lowered then
            return true
        end
    end

    return false
end

--- The client preference is read inside a pcall: older clients and the test
--- mock may not provide the preference API, and FAF strict globals raise on an
--- unknown read instead of returning nil.
function Locale.ReadPreference()
    local ok, value = pcall(function()
        return GetPreference(Locale.PreferenceId)
    end)
    if ok and Locale.IsSupported(value) then
        return string.lower(value)
    end

    return false
end

function Locale.WritePreference(language)
    pcall(function()
        SetPreference(Locale.PreferenceId, language)
    end)
end

--- Switches the panel language. Unknown codes are ignored, so a stale
--- preference file can never leave the UI without strings.
function Locale.SetLanguage(language)
    if not Locale.IsSupported(language) then
        return false
    end

    Locale.Language = string.lower(language)
    Locale.WritePreference(Locale.Language)
    return true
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

--- Upper-case language code for the toggle button ("EN", "RU").
function Locale.Label()
    return string.upper(Locale.Language)
end

--- en -> ru -> en ... The panel button calls this; the preference is written,
--- so the choice is remembered.
function Locale.Cycle()
    local count = table.getn(Locale.Languages)
    for index = 1, count do
        if Locale.Languages[index] == Locale.Language then
            local nextIndex = index + 1
            if nextIndex > count then
                nextIndex = 1
            end
            Locale.SetLanguage(Locale.Languages[nextIndex])
            return Locale.Language
        end
    end

    Locale.SetLanguage(Locale.Languages[1])
    return Locale.Language
end

--- Called once at load: a stored choice wins, otherwise English.
function Locale.Initialise()
    local stored = Locale.ReadPreference()
    if stored then
        Locale.Language = stored
    end
    return Locale.Language
end

Locale.Initialise()

return Locale
