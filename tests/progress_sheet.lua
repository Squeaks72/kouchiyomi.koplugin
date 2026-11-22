--[[
    The progress prompt drawn as BookOrbit's sheet (uchi/progress_sheet) and what feeds it. Plain Lua 5.1:
      lua5.1 tests/progress_sheet.lua     (from the plugin folder)
--]]
package.path = "./?.lua;" .. package.path
local real = { ["uchi/labels"] = true, ["uchi/sync"] = true, ["uchi/api"] = true, ["uchi/progress_sheet"] = true }
local shown, opened = {}, {}
local UIManager = {
    show = function(_self, w) table.insert(shown, w) end,
    isWidgetShown = function(_self, w) for _i, s in ipairs(shown) do if s == w then return true end end return false end,
    nextTick = function(_self, fn) fn() end,
}
local theme = { available = false }
local stubs = {
    ["ui/uimanager"] = UIManager,
    ["ui/network/manager"] = { isOnline = function() return true end },
    ["ui/widget/confirmbox"] = { new = function(_self, o) o.confirmbox = true; return o end },
    ["libs/libkoreader-lfs"] = { attributes = function() return nil end },
    ["uchi/ui_theme"] = theme,
    ["uchi/cache"] = { existingCoverPath = function() return nil end },
}
local dummy = setmetatable({}, { __index = function() return function() end end, __call = function() return {} end })
table.insert(package.loaders, 2, function(name)
    if real[name] then return nil end
    local stub = stubs[name] or dummy
    return function() return stub end
end)
local Sync = require("uchi/sync")
local API = require("uchi/api")
local Sheet = require("uchi/progress_sheet")

local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end

local function chapter(n, progress)
    return { id = "b" .. n, seriesId = "s1", seriesTitle = "Stub", name = "Chapter " .. n,
             metadata = { title = "Chapter " .. n, number = tostring(n), numberSort = n },
             media = { pagesCount = 20 }, readProgress = progress }
end

-- chaptersAhead
check("12 -> 17 is 5", Sync.chaptersAhead(chapter(17), chapter(12)) == 5)
check("16.5 -> 17 is 1", Sync.chaptersAhead(chapter(17), { metadata = { numberSort = 16.5 } }) == 1)
check("same number is nil", Sync.chaptersAhead(chapter(12), chapter(12)) == nil)
check("behind is nil", Sync.chaptersAhead(chapter(3), chapter(12)) == nil)
check("unknown is nil", Sync.chaptersAhead(chapter(3), {}) == nil)

-- parse_iso: round trip through os.date("!...")
local t = os.time() - 7200
check("ISO UTC parsed to epoch", API.parse_iso(os.date("!%Y-%m-%dT%H:%M:%S.000Z", t)) == t, API.parse_iso(os.date("!%Y-%m-%dT%H:%M:%S.000Z", t)) .. " vs " .. t)
check("garbage is nil", API.parse_iso("yesterday") == nil and API.parse_iso(nil) == nil)

-- thereLine
check("there line without seen", Sheet.thereLine("Ch. 17, page 3 of 22", nil) == "Ch. 17, page 3 of 22")
check("there line names the device", Sheet.thereLine("Ch. 17", { device = "Pixel 8" }) == "Ch. 17, Pixel 8")

-- get_position_seen: onDeck's lastDevice first, then history
local api = setmetatable({}, { __index = API })
api.get_home = function() return { onDeck = { { id = "b17", lastDevice = { name = "Pixel 8", at = "2026-11-22T10:00:00.000Z" } } } } end
api.get_history = function() return { content = { { book_id = "b9", created_at = "2026-11-21T10:00:00.000Z" } } } end
local seen = api:get_position_seen("b17")
check("device from onDeck", seen.device == "Pixel 8" and seen.at ~= nil)
seen = api:get_position_seen("b9")
check("time from history, no device", seen.device == nil and seen.at ~= nil)
check("unknown book is empty", next(api:get_position_seen("b1")) == nil)

-- the catch-up uses the sheet when BookOrbit is there, and its answers mean the same as the ConfirmBox's
local function device(target)
    shown, opened = {}, {}
    Sync.catchup_declined, Sync.catchup_dialog = {}, nil
    local s = setmetatable({}, { __index = Sync })
    s.plugin = {
        settings = { sync_progress = true, sync_series_catchup = "prompt" },
        i18n = { _ = function(x) return x end, T = function(x, a, b, c)
            return (x:gsub("%%1", tostring(a)):gsub("%%2", tostring(b)):gsub("%%3", tostring(c))) end },
        notify = function() end,
        openModeFor = function() return "download" end,
        api = {
            get_book = function(_a, id) return chapter(tonumber(id:sub(2))) end,
            get_series_position = function() return target, "furthest" end,
        },
    }
    s.getOrMatchBook = function() return "b12" end
    s.getSeriesIdForDoc = function() return "s1" end
    s.getBookLocalPath = function() return nil end
    s.isDownloading = function() return false end
    s.downloadBook = function(_s, b) table.insert(opened, b.id) end
    local ui = { document = { file = "/x/Chapter 12.cbz" }, view = { state = { page = 4, page_count = 20 } } }
    return s, ui
end

local captured
Sheet.show = function(_plugin, opts) captured = opts; local page = { sheet = true }; table.insert(shown, page); return page end
theme.available = true
local s, ui = device(chapter(17, { page = 3 }))
check("took over", s:promptSeriesCatchUp(ui, false, chapter(12)) == true)
check("sheet, not a ConfirmBox", captured and Sync.catchup_dialog and Sync.catchup_dialog.sheet)
check("here names chapter and page", captured.here == "Ch. 12, page 4 of 20", captured.here)
check("there names chapter and page", captured.there == "Ch. 17, page 3 of 20", captured.there)
check("jump names the chapter", captured.jump_label == "Jump to Ch. 17", captured.jump_label)
check("note says how far and how", captured.note == "5 chapters ahead. It is not on this device yet and will be downloaded.", captured.note)
check("setting row", captured.setting_value == "Ask")
check("no second sheet while one is up", s:promptSeriesCatchUp(ui, false, chapter(12)) == true and #shown == 1)
captured.on_jump()
check("jump downloads the chapter", opened[1] == "b17")
s, ui = device(chapter(17, { page = 3 }))
s:promptSeriesCatchUp(ui, false, chapter(12))
captured.on_stay()
check("stay is remembered", Sync.catchup_declined["s1>b17"] == true)

-- and falls back to the ConfirmBox when the sheet cannot be drawn
Sheet.show = function() return false end
s, ui = device(chapter(17, { page = 3 }))
s:promptSeriesCatchUp(ui, false, chapter(12))
check("ConfirmBox fallback", Sync.catchup_dialog and Sync.catchup_dialog.confirmbox == true)

print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
