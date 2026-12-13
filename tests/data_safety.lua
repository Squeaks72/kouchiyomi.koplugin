--[[
    The 0.38.0 data-safety fixes, in plain Lua 5.1 with KOReader stubbed:
      lua5.1 tests/data_safety.lua     (from the plugin folder)
    * a page request belongs to one file and expires (it used to land on whatever opened next)
    * a push on close/sleep needs reading since the chapter opened or the plugin moved it
    * a bookmark listing that may be cut short is never read as "deleted on the server"
--]]
package.path = "./?.lua;" .. package.path
local real = { ["uchi/sync"] = true, ["uchi/bookmarks"] = true, ["uchi/labels"] = true }
local dummy = setmetatable({}, { __index = function() return function() end end, __call = function() return {} end })
local stubs = { ["ui/uimanager"] = { nextTick = function(_s, fn) fn() end, scheduleIn = function() end } }
table.insert(package.loaders, 2, function(name)
    if real[name] then return nil end
    local stub = stubs[name] or dummy
    return function() return stub end
end)
local Sync = require("uchi/sync")
local Bookmarks = require("uchi/bookmarks")

local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end

-- page requests
Sync.requestGoto("/k/A/Chapter 3.cbz", 12)
check("the file it was for gets it", Sync.claimGoto("/k/A/Chapter 3.cbz") == 12)
check("claimed once", Sync.claimGoto("/k/A/Chapter 3.cbz") == nil)
Sync.requestGoto("/k/A/Chapter 3.cbz", "last")
check("another file does not", Sync.claimGoto("/k/novel.epub") == nil)
check("and the request is gone after it", Sync.claimGoto("/k/A/Chapter 3.cbz") == nil)
Sync.requestGoto("/k/A/Chapter 4.cbz", "last")
Sync.pending_goto_ts = os.time() - 120
check("a stale request expires", Sync.claimGoto("/k/A/Chapter 4.cbz") == nil)
Sync.requestGoto("/k/A/Chapter 5.cbz", "last")
check("last page is asked for as 'last'", Sync.claimGoto("/k/A/Chapter 5.cbz") == "last")

-- the baseline
local plugin = { ui = { view = { state = { page = 25 } } } }
Sync.setBaseline(plugin, 25)
check("left where it opened: nothing to push", not Sync.movedSinceBaseline(plugin))
plugin.ui.view.state.page = 26
check("a page turned: push", Sync.movedSinceBaseline(plugin))
Sync.setBaseline(plugin, 30)
plugin.ui.view.state.page = 30
check("moved there by the plugin (a pull): nothing to push", not Sync.movedSinceBaseline(plugin))
check("no baseline known: push as before", Sync.movedSinceBaseline({ ui = plugin.ui }))

-- bookmarks
local rows
local p = { settings = { bookmark_snapshots = {} }, saveSettings = function() end,
    api = { BOOKMARKS_CAP = 500, get_bookmarks = function(_s, sid) return { content = rows(sid) } end } }
local bm = Bookmarks:new(p)
rows = function() return { { book_id = "b1", page = 4 }, { book_id = "b1", page = 9 } } end
local all, complete = bm:fetchServerBookmarks("s1")
check("a series' marks are a complete answer", complete == true and all.b1[4] and all.b1[9])
_all, complete = bm:fetchServerBookmarks(nil)
check("the account listing without adult=1 is not", complete == false)
rows = function() local r = {} for i = 1, 500 do r[i] = { book_id = "b" .. i, page = 1 } end return r end
_all, complete = bm:fetchServerBookmarks("s1")
check("a full page of 500 may be cut short", complete == false)

-- the 3-way merge of a closed chapter with an incomplete answer keeps the local mark
local Sidecar = { readLocalBookmarks = function() return { [4] = true, [7] = true } end, openDocSettings = function() return nil end }
package.loaded["uchi/sidecar"] = Sidecar
package.loaded["uchi/bookmarks"] = nil
Bookmarks = require("uchi/bookmarks")
local ops = {}
p.settings.bookmark_snapshots = { b1 = { 4, 7 } }
bm = Bookmarks:new(p)
bm._serverOp = function(_s, id, page, op) table.insert(ops, op .. page) return true end
local deleted = {}
Sidecar.openDocSettings = function() return { readSetting = function() return {} end, saveSetting = function(_s, k, v) deleted[k] = v end } end
bm:syncClosedDocument("/k/A/Chapter 1.cbz", "b1", { [4] = true }, false)
check("incomplete answer: page 7 is not removed here", deleted.annotations == nil, deleted.annotations)
bm:syncClosedDocument("/k/A/Chapter 1.cbz", "b1", { [4] = true }, true)
check("complete answer: page 7 was removed there, so here too", deleted.annotations ~= nil)
bm:forgetChapter("b1")
check("a new file forgets what was agreed with the old one", p.settings.bookmark_snapshots.b1 == nil)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
