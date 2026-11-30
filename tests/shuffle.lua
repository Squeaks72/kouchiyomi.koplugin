--[[
    Shuffle read (uchi/shuffle) against stubs: when the mode is on, what is asked of the server, and how a pick is
    opened.  lua5.1 tests/shuffle.lua   (from the plugin folder)
--]]
local plugin_dir = os.getenv("KOUCHIYOMI_DIR") or "."
package.path = plugin_dir .. "/?.lua;" .. package.path

local shown, opened = {}, {}
package.preload["ui/uimanager"] = function()
    return { show = function(_, w) shown[#shown + 1] = w end, close = function() end, nextTick = function(_, f) f() end }
end
package.preload["ui/widget/buttondialog"] = function() return { new = function(_, o) return o end } end
package.preload["ui/network/manager"] = function() return { runWhenOnline = function(_, f) f() end } end
package.preload["apps/filemanager/filemanagerutil"] = function()
    return { openFile = function(_, path) opened[#opened + 1] = path end }
end
package.preload["uchi/adult"] = function() return { inAdultLibrary = function(_, sid) return sid == "adult" end } end
local Sync = { usableChapter = function(path) return path == "/here.cbz" end }
package.preload["uchi/sync"] = function() return Sync end

local Shuffle = require("uchi/shuffle")

local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end

local function plugin(o)
    o = o or {}
    local p = { settings = o.settings or {}, ui = {}, notes = {}, asked = {}, streamed = {}, downloaded = {} }
    p.i18n = { _ = function(s) return s end, T = function(s, a) return (s:gsub("%%1", tostring(a))) end }
    function p:saveSettings() end
    function p:notify(m) self.notes[#self.notes + 1] = m end
    function p:openModeFor() return o.mode or "download" end
    local queue = o.picks or {}
    p.api = {
        shuffle = function(_, params)
            p.asked[#p.asked + 1] = params
            if o.status then return nil, "no", o.status end
            return { pick = table.remove(queue, 1) or false }
        end,
        get_book = function(_, id) return { id = id } end,
    }
    p.sync = {
        getBookLocalPath = function(_, book) return book.id == "local" and "/here.cbz" or "/nowhere.cbz" end,
        isDownloading = function() return false end,
        downloadBook = function(_, book, _t, done) p.downloaded[#p.downloaded + 1] = book.id; done("/got.cbz") end,
    }
    p.stream = { open = function(_, book, page) p.streamed[#p.streamed + 1] = { book.id, page } end }
    return p
end

-- seen
local seen = Shuffle.seenWith({ "a", "b" }, "a", nil, "c")
check("seen keeps order, newest last, no repeats", table.concat(seen, ",") == "b,a,c", table.concat(seen, ","))
local many = {}
for i = 1, 60 do many[i] = "s" .. i end
check("seen is bounded", #Shuffle.seenWith(many, "x") == Shuffle.SEEN_MAX)

-- params
local p = plugin({ settings = { shuffle = { series_id = "s1", seen = { "s0" } }, hidden_libraries = { lib_b = "B", lib_a = "A" } } })
local params = Shuffle.params(p, "s1", false)
check("a jump names the series and passes over it", params.within == "s1" and params.exclude == "s0,s1", params.exclude)
check("hidden libraries are left out", params.without == "lib_a,lib_b", params.without)
check("18+ is not asked for by default", params.adult == nil)
local a = plugin({ picks = { { seriesId = "s2", bookId = "b" } } })
Shuffle.pick(a, "adult")
check("a jump inside an 18+ library may stay in it", a.asked[1].adult == true)

-- pick answers
check("an old server is said to be unsupported", select(2, Shuffle.pick(plugin({ status = 404 }))) == "unsupported")
check("another failure is an error", select(2, Shuffle.pick(plugin({ status = 500 }))) == "error")
check("no pick is none", select(2, Shuffle.pick(plugin())) == "none")

-- opening
local d = plugin({ picks = { { seriesId = "s2", bookId = "far", title = "Two" } } })
Shuffle.go(d)
check("a chapter not on the device is downloaded and opened", d.downloaded[1] == "far" and opened[#opened] == "/got.cbz")
check("the mode is on for that series", Shuffle.isActive(d, "s2") and not Shuffle.isActive(d, "s1"))
local l = plugin({ picks = { { seriesId = "s3", bookId = "local", restart = true } } })
Sync.pending_goto_page = nil
Shuffle.go(l)
check("a downloaded chapter opens as it is", #l.downloaded == 0 and opened[#opened] == "/here.cbz")
check("a reread starts at page one", Sync.pending_goto_page == 1)
local s = plugin({ mode = "stream", picks = { { seriesId = "s4", bookId = "far", restart = true } } })
Shuffle.go(s)
check("stream mode streams, a reread from page one", s.streamed[1] and s.streamed[1][2] == 1 and #s.downloaded == 0)
Shuffle.stop(s)
check("stop ends it", not Shuffle.isActive(s, "s4"))

-- end of a series
local off = plugin({ picks = { { seriesId = "s9", bookId = "far" } } })
check("outside a shuffle read the usual end applies", Shuffle.atSeriesEnd(off, "s1") == false and #off.asked == 0)
local on = plugin({ settings = { shuffle = { series_id = "s1" } }, picks = { { seriesId = "s9", bookId = "far" } } })
local left = 0
check("auto-advance reads straight on", Shuffle.atSeriesEnd(on, "s1", { leave = function() left = left + 1 end }) == true)
check("  to the new series, leaving what was on screen", Shuffle.isActive(on, "s9") and left == 1)
local ask = plugin({ settings = { auto_advance = false, shuffle = { series_id = "s1" } }, picks = { { seriesId = "s9", bookId = "far" } } })
shown = {}
check("without auto-advance it asks", Shuffle.atSeriesEnd(ask, "s1") == true and #shown == 1 and #ask.downloaded == 0)
shown[1].buttons[1][1].callback()
check("  and Read it opens it", ask.downloaded[1] == "far" and Shuffle.isActive(ask, "s9"))
local same = plugin({ settings = { shuffle = { series_id = "s1" } }, picks = { { seriesId = "s1", bookId = "far" } } })
check("the same series again is no next series", Shuffle.atSeriesEnd(same, "s1") == false and #same.downloaded == 0)

print(string.format("%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
