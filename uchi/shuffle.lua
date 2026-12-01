--[[
    Shuffle read: a random series, read on to its end, then another; and a jump to a different series of the same
    library at any moment. The server picks (GET /api/shuffle, Uchiyomi's own Shuffle read), by the same rules as the
    web app: unread series first, opened where you left off, a finished one from its first chapter.

    Starting one asks which library: all of them, or one (the last choice first). That choice holds for the whole
    read, jumps and series ends alike; with all libraries, a jump still stays in the library of the series it leaves.

    The mode is one saved setting, `shuffle = { series_id, seen, library }`. It is ON for a chapter exactly when that chapter
    belongs to `series_id`, so opening anything else is simply outside it; picking a chapter in the browser or choosing
    Stop ends it. `seen` are the series already landed on, passed back so the next pick is a fresh one.

    Libraries hidden on this device are never picked. 18+ follows the "Show 18+" setting, except that a jump made from
    inside an 18+ library may stay in it.
--]]

local UIManager = require("ui/uimanager")
local Hidden = require("uchi/hidden")

local Shuffle = {}

Shuffle.SEEN_MAX = 40

local function state(plugin)
    local s = plugin.settings.shuffle
    return type(s) == "table" and s or nil
end

function Shuffle.isActive(plugin, series_id)
    local s = state(plugin)
    return s ~= nil and s.series_id ~= nil and series_id ~= nil and tostring(s.series_id) == tostring(series_id)
end

function Shuffle.stop(plugin)
    if plugin.settings.shuffle then
        -- false, not nil: saving copies the keys that exist, and a missing one would leave the old value in the file.
        plugin.settings.shuffle = false
        plugin:saveSettings(true)
    end
end

--- `seen` with each of `ids` moved to the newest end, bounded.
function Shuffle.seenWith(seen, ...)
    local out = {}
    for _i, id in ipairs(type(seen) == "table" and seen or {}) do out[#out + 1] = tostring(id) end
    for i = 1, select("#", ...) do
        local id = select(i, ...)
        if id then
            id = tostring(id)
            for j = #out, 1, -1 do if out[j] == id then table.remove(out, j) end end
            out[#out + 1] = id
        end
    end
    while #out > Shuffle.SEEN_MAX do table.remove(out, 1) end
    return out
end

--- The request's parameters. `within` is a series being left for another of its library, `after` one just finished
-- (never picked again), `library` the one chosen for this read (nil for all).
function Shuffle.params(plugin, within, adult_within, library, after)
    local s = state(plugin)
    local seen = Shuffle.seenWith(s and s.seen, within or after)
    local hidden = {}
    for id in pairs(Hidden.libraries(plugin)) do hidden[#hidden + 1] = tostring(id) end
    table.sort(hidden)
    return {
        within = within,
        after = after,
        library = library,
        exclude = #seen > 0 and table.concat(seen, ",") or nil,
        without = #hidden > 0 and table.concat(hidden, ",") or nil,
        adult = adult_within or nil,
    }
end

--[[
    Ask the server. Returns the pick, or nil and why: "none" | "unsupported" | "error", message.
    opts.library: the library just chosen for a new read ("" for all). Without it, a running read keeps its own: at a
    series end (opts.after) and on a jump from its series. A jump from any other chapter starts with all libraries.
    The pick carries `scope`, the library the read is kept to from here.
--]]
function Shuffle.pick(plugin, within, opts)
    opts = opts or {}
    if not plugin.api then return nil, "error", "Not configured" end
    local scope = opts.library
    if scope == nil and (opts.after or Shuffle.isActive(plugin, within)) then
        scope = state(plugin) and state(plugin).library
    end
    if scope == "" then scope = nil end
    local adult = false
    if within then
        local ok, yes = pcall(require("uchi/adult").inAdultLibrary, plugin, within)
        adult = ok and yes == true
    end
    local res, err, code = plugin.api:shuffle(Shuffle.params(plugin, within, adult, scope, opts.after))
    if type(res) ~= "table" then
        if code == 404 then return nil, "unsupported" end
        return nil, "error", tostring(err)
    end
    -- A JSON null decodes to a marker, not to nil.
    local pick = res.pick
    if type(pick) ~= "table" or not pick.bookId or not pick.seriesId then return nil, "none" end
    pick.scope = scope
    return pick
end

--- The libraries offered when a read starts: those this device does not hide, 18+ only while it is listed; the last
-- one chosen first. Entries are { id, name }, "" being all of them.
function Shuffle.choices(plugin, libraries)
    local _ = plugin.i18n._
    local last = plugin.settings.shuffle_library_last or ""
    local out = { { id = "", name = _("All libraries") } }
    for _i, lib in ipairs(type(libraries) == "table" and (libraries.content or libraries) or {}) do
        if type(lib) == "table" and lib.id and not Hidden.isLibrary(plugin, lib.id)
            and (not lib.adult or (plugin.api and plugin.api.reveal_all)) then
            out[#out + 1] = { id = tostring(lib.id), name = lib.name or tostring(lib.id) }
        end
    end
    for i = 2, #out do
        if out[i].id == last then table.insert(out, 1, table.remove(out, i)); break end
    end
    return out
end

--- Ask which library, then call `chosen(id)`. Nothing to ask with one library or none, or if they cannot be read.
function Shuffle.chooseLibrary(plugin, chosen)
    local choices = Shuffle.choices(plugin, plugin.api and plugin.api:get_libraries())
    if #choices <= 2 then return chosen("") end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local buttons = {}
    for _i, c in ipairs(choices) do
        buttons[#buttons + 1] = { { text = c.name, callback = function()
            UIManager:close(dialog)
            plugin.settings.shuffle_library_last = c.id
            plugin:saveSettings(true)
            chosen(c.id)
        end } }
    end
    dialog = ButtonDialog:new{ title = plugin.i18n._("Shuffle which library?"), buttons = buttons }
    UIManager:show(dialog)
end

local function explain(plugin, why, message, within)
    local _ = plugin.i18n._
    local T = plugin.i18n.T
    if why == "unsupported" then
        plugin:notify(_("This Uchiyomi server does not have Shuffle read yet. Update the server."), "error")
    elseif why == "none" then
        plugin:notify(within and _("There is no other series in this library.") or _("Nothing to pick from yet."), "info")
    else
        plugin:notify(T(_("Could not pick a series: %1"), tostring(message)), "error")
    end
end

--[[
    Open a pick: the downloaded file when it is on the device, else download or stream it by the usual open mode.
    how = {
        leave     = function() close whatever is on screen over the file (a stream viewer, the browser) end,
        open_file = function(path) open a downloaded chapter end,
    }
    The mode moves to the new series only as its chapter is opened, so a failed download leaves things as they were.
--]]
function Shuffle.open(plugin, pick, how)
    how = how or {}
    local _ = plugin.i18n._
    local T = plugin.i18n.T
    local book, err = plugin.api:get_book(pick.bookId)
    if type(book) ~= "table" then
        plugin:notify(T(_("Could not open the chapter: %1"), tostring(err)), "error")
        return false
    end
    book.seriesId = book.seriesId or pick.seriesId
    local sync = plugin.sync
    local Sync = require("uchi/sync")

    local function land()
        local s = state(plugin)
        plugin.settings.shuffle = {
            series_id = tostring(pick.seriesId),
            seen = Shuffle.seenWith(s and s.seen, s and s.series_id, pick.seriesId),
            library = pick.scope,
        }
        -- Written at once: the chapter about to open gets a new plugin instance, which reads the file.
        plugin:saveSettings(true)
        plugin:notify(T(pick.restart and _("Shuffle: %1 (from the start)") or _("Shuffle: %1"), tostring(pick.title or book.seriesTitle or "")), "info")
        if how.leave then how.leave() end
    end
    local function open_file(path)
        land()
        -- A reread starts at page one whatever this device remembers about the file.
        if pick.restart then Sync.pending_goto_page = 1 end
        if how.open_file then
            how.open_file(path)
        else
            UIManager:nextTick(function()
                require("apps/filemanager/filemanagerutil").openFile(plugin.ui, path)
            end)
        end
    end

    local path = sync:getBookLocalPath(book, book.seriesTitle)
    if path and Sync.usableChapter(path, true) then
        open_file(path)
    elseif sync:isDownloading(book.id) then
        sync:openWhenReady(book, path, open_file)
    elseif plugin:openModeFor(book) == "stream" then
        land()
        UIManager:nextTick(function() plugin.stream:open(book, pick.restart and 1 or nil) end)
    else
        sync:downloadBook(book, book.seriesTitle, open_file)
    end
    return true
end

--- Pick and open, once online. `within`: jump from that series to another. Without it a new read starts, asking
-- which library first.
function Shuffle.go(plugin, within, how)
    require("ui/network/manager"):runWhenOnline(function()
        local function with(library)
            local pick, why, message = Shuffle.pick(plugin, within, { library = library })
            if not pick then return explain(plugin, why, message, within) end
            Shuffle.open(plugin, pick, how)
        end
        if within then return with(nil) end
        Shuffle.chooseLibrary(plugin, with)
    end)
end

--[[
    The last chapter of the shuffled series has been finished. Reads straight on when chapters auto-advance, else asks.
    Returns false when this is not a shuffle read, or nothing could be picked: the usual end-of-chapter dialog applies.
--]]
function Shuffle.atSeriesEnd(plugin, series_id, how)
    if not Shuffle.isActive(plugin, series_id) then return false end
    local pick, why, message = Shuffle.pick(plugin, nil, { after = series_id })
    -- Reading the same series again at once is no "next".
    if not pick or tostring(pick.seriesId) == tostring(series_id) then
        if why == "error" then explain(plugin, why, message) end
        return false
    end
    if plugin.settings.auto_advance ~= false then
        Shuffle.open(plugin, pick, how)
        return true
    end
    local _ = plugin.i18n._
    local T = plugin.i18n.T
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function close() UIManager:close(dialog) end
    dialog = ButtonDialog:new{
        title = T(_("Series finished.\nNext: %1"), tostring(pick.title or "")),
        buttons = {
            { { text = _("Read it"), is_enter_default = true, callback = function() close(); Shuffle.open(plugin, pick, how) end } },
            { { text = _("Another one"), callback = function()
                close()
                local s = state(plugin)
                if s then s.seen = Shuffle.seenWith(s.seen, pick.seriesId) end
                Shuffle.atSeriesEnd(plugin, series_id, how)
            end } },
            { { text = _("Stop shuffling"), callback = function() close(); Shuffle.stop(plugin) end },
              { text = _("Close"), callback = close } },
        },
    }
    UIManager:show(dialog)
    return true
end

return Shuffle
