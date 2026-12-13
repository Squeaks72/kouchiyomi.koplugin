--[[
    Chapter labels, mirroring Uchiyomi's web app (web/lib/format.ts):
    "Ch. 944" for chapters, "Vol. 3" for volume-style archives, and the
    raw name when there is no number. Used everywhere a chapter is named
    (lists, dialogs, notifications) so the plugin reads like the same app.
--]]

local Labels = {}

local CHAPTER_MARKS = { "%f[%a]ch%.?%s*%d", "%f[%a]chap%.?%s*%d", "%f[%a]chapter%.?%s*%d", "%f[%a]chapitre%.?%s*%d", "%f[%a]episode%.?%s*%d", "%f[%a]ep%.?%s*%d" }
local VOLUME_MARKS = { "%f[%a]tome%.?%s*%d", "%f[%a]volume%.?%s*%d", "%f[%a]vol%.?%s*%d", "%f[%a][tv]%.?%d", "%f[%a][tv]%.?%s%d" }

local function any(s, patterns)
    for _i, p in ipairs(patterns) do
        if s:find(p) then return true end
    end
    return false
end

--- "Tome 01", "Berserk T41", "v01" are volumes; a chapter marker wins.
--- "today", "yesterday", "3 d ago", "5 wk ago" for an ISO-8601 UTC time ("2026-12-10T08:00:00.000Z"), or nil.
-- `now` (seconds, UTC) is for tests.
function Labels.ago(iso, now)
    if type(iso) ~= "string" then return nil end
    local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then
        y, mo, d = iso:match("^(%d+)-(%d+)-(%d+)")
        if not y then return nil end
        h, mi, s = 0, 0, 0
    end
    -- Days since the epoch for a civil date (Howard Hinnant's algorithm): no os.time, which reads local time.
    local function days(yy, mm, dd)
        yy = mm <= 2 and yy - 1 or yy
        local era = math.floor(yy / 400)
        local yoe = yy - era * 400
        local doy = math.floor((153 * (mm + (mm > 2 and -3 or 9)) + 2) / 5) + dd - 1
        local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
        return era * 146097 + doe - 719468
    end
    local t = days(tonumber(y), tonumber(mo), tonumber(d)) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
    local age = math.floor(((now or os.time()) - t) / 86400)
    local _ = require("uchi/i18n")._
    local T = require("uchi/i18n").T
    if age <= 0 then return _("today") end
    if age == 1 then return _("yesterday") end
    if age < 14 then return T(_("%1 d ago"), age) end
    if age < 60 then return T(_("%1 wk ago"), math.floor(age / 7)) end
    return T(_("%1 mo ago"), math.floor(age / 30))
end

function Labels.isVolumeName(name)
    if not name or name == "" then return false end
    local s = tostring(name):lower()
    return not any(s, CHAPTER_MARKS) and any(s, VOLUME_MARKS)
end

local function number_of(book)
    local n = book.metadata and book.metadata.number
    if n == nil or n == "" then n = book.number end
    if n == nil or n == "" then return nil end
    n = tostring(n)
    -- "944.0" -> "944"
    n = n:gsub("%.0+$", "")
    return n
end

-- Lower-cased, with spaces and punctuation gone: "Boruto: Naruto" and the folder name "Boruto - Naruto" are one key,
-- and so are "College?" and the "College_" a file system made of it.
local function key(s)
    return (tostring(s or ""):lower():gsub("[%s%p]+", ""))
end

--- A chapter's title without the series it leads with. Uchiyomi can name a file "Blue Box - Chapter 211" (SERIES_IN_NAMES),
-- and the title the server answers with is that file name; under a "Blue Box" heading, in a chapter list or on a
-- screen that already says the series, the prefix is noise, and it hides the one thing worth reading: the chapter.
--   "Blue Box - Chapter 211" -> "Chapter 211"        (series known, spelt the same)
--   "Boruto - Naruto Next Generations - Chapter 64"  (series unknown or spelt differently: the LAST " - " splits it,
--       when what follows is a word and a number and what leads it is not itself a chapter)
-- Anything else comes back unchanged, so a plain "Chapter 211" or a source's own "Ch. 5 - The Storm" is left alone.
function Labels.stripSeries(title, series_title)
    if type(title) ~= "string" or title == "" then return title end
    if type(series_title) == "string" and series_title ~= "" then
        if title:sub(1, #series_title):lower() == series_title:lower() then
            local rest = title:sub(#series_title + 1)
            local tail = rest:match("^%s*%-+%s*(%S.*)$") or rest:match("^%s*\226\128\147%s*(%S.*)$")
                or rest:match("^%s*\226\128\148%s*(%S.*)$") or rest:match("^%s*:%s*(%S.*)$")
                or rest:match("^%s*\194\183%s*(%S.*)$") or rest:match("^%s+(%S.*)$")
            if tail then return tail end
        end
    end
    local head, tail = title:match("^(.+)%s+%-%s+(%S.*)$")
    if not head then return title end
    -- Greedy head: the split is at the last " - ". The tail has to be a chapter ("Chapter 211", "Days 240", "# 5"), and
    -- the head must not be one ("Chapter 12 - Part 2" is a chapter with a part, not a series).
    if not tail:match("^[%a%.]+%s*#?%s*%d") and not tail:match("^#%s*%d") then return title end
    if head:match("^[%a%.]+%s*#?%s*%d") then return title end
    if type(series_title) == "string" and series_title ~= "" then
        local h, s = key(head), key(series_title)
        if h == "" or s == "" or (not h:find(s, 1, true) and not s:find(h, 1, true)) then return title end
    end
    return tail
end

function Labels.rawTitle(book, series_title)
    local title = (book.metadata and book.metadata.title ~= "" and book.metadata.title) or book.name or "?"
    return Labels.stripSeries(title, series_title or book.seriesTitle)
end

--- "Ch. 944" / "Vol. 3", or the name when there is no number.
function Labels.chapter(book)
    if type(book) ~= "table" then return "?" end
    local n = number_of(book)
    if not n then return Labels.rawTitle(book) end
    local name = book.name or (book.metadata and book.metadata.title)
    return (Labels.isVolumeName(name) and "Vol. " or "Ch. ") .. n
end

--- What the chapter's title says beyond its number ("Ch. 5: The Storm" ->
-- "The Storm"), or nil when the title is just a restatement of the number.
function Labels.subtitle(book, series_title)
    if type(book) ~= "table" then return nil end
    local title = Labels.rawTitle(book, series_title)
    local n = number_of(book)
    if not n then return nil end
    local rest = title:match("^%s*[Cc]h%a*%.?%s*[%d%.]+%s*[:%-–—]*%s*(.*)$")
        or title:match("^%s*[Vv]ol%a*%.?%s*[%d%.]+%s*[:%-–—]*%s*(.*)$")
        or title:match("^%s*[Ee]p%a*%.?%s*[%d%.]+%s*[:%-–—]*%s*(.*)$")
    if rest then
        rest = rest:gsub("^%s+", ""):gsub("%s+$", "")
        return rest ~= "" and rest or nil
    end
    -- "One Piece 944", "944" and friends carry nothing beyond the number.
    local stripped = title
    if series_title and series_title ~= "" then
        local st = series_title:gsub("%p", "%%%0")
        stripped = stripped:gsub("^%s*" .. st, "")
    end
    local num = n:gsub("%p", "%%%0")
    stripped = stripped:gsub(num, ""):gsub("[%s%p]+", "")
    if stripped == "" then return nil end
    return title
end

--- "One Piece · Ch. 944" when with_series, else "Ch. 944".
function Labels.display(book, with_series, series_title)
    local label = Labels.chapter(book)
    local st = series_title or (type(book) == "table" and book.seriesTitle)
    if with_series and st and st ~= "" then return st .. " · " .. label end
    return label
end

return Labels
