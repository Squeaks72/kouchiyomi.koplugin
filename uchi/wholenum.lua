--[[
    "Whole chapters only": a reader who wants 12 and 13 but not the 12.5 recap or the 13.1 omake between them.

    A preference of this device. The server still holds the fractional chapters and every other Uchiyomi app still lists
    them; this device passes over them when it picks the chapter after (or before) the one being read, where it catches
    up to, what it reads ahead, which chapter is next unread, and what a series' chapter list shows. A fractional chapter
    that is already open (or already downloaded) keeps working, syncing and finishing as it always did.

    A chapter with no number at all (a special, an extra) is not fractional: only a number that is not whole is passed
    over, because "no number" is not evidence of anything.
--]]

local Whole = {}

--- The chapter number a book carries, the way the rest of the plugin reads it.
function Whole.number(book)
    if type(book) ~= "table" then return nil end
    local m = book.metadata or {}
    return tonumber(m.numberSort) or tonumber(m.number) or tonumber(book.number)
end

--- Is this chapter's number not a whole number (12.5, 7.1)?
function Whole.isFractional(book)
    local n = Whole.number(book)
    return n ~= nil and n ~= math.floor(n)
end

--- Is the setting on? `settings` is the plugin's settings table.
function Whole.enabled(settings)
    return type(settings) == "table" and settings.whole_chapters_only == true
end

--- Should this chapter be passed over under `settings`?
function Whole.skips(settings, book)
    return Whole.enabled(settings) and Whole.isFractional(book)
end

--- `list` without the chapters to pass over, in the same shape (an array, or a response with `content`).
function Whole.filter(settings, list)
    if not Whole.enabled(settings) or type(list) ~= "table" then return list end
    local function keep(arr)
        local out = {}
        for _i, b in ipairs(arr) do
            if not Whole.isFractional(b) then table.insert(out, b) end
        end
        return out
    end
    if type(list.content) == "table" then
        local copy = {}
        for k, v in pairs(list) do copy[k] = v end
        copy.content = keep(list.content)
        return copy
    end
    return keep(list)
end

return Whole
