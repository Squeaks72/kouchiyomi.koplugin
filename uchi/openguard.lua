--[[
    A chapter that will not open: say why, and offer the ways out.

    KOReader has a single message for two very different failures -- "No reader engine for this file or invalid
    file." -- shown both when the engine refuses the file and when ANY Lua error is raised while the reader is
    being put together (readerui.lua, the doShowReader coroutine: closing the chapter you were on, building the new
    reader, every plugin's ReaderReady). The real error only goes to crash.log, which a Kobo reader never sees.

    So the two places it can fail are wrapped, once per process:
      * ReaderUI.doShowReader -- under xpcall, so a crash is recorded with its traceback, then raised again
        unchanged, so KOReader behaves exactly as before;
      * DocumentRegistry.openDocument -- a nil while a reader is being opened is the engine refusing the file; the
        provider is asked once more to get the reason it gave, which openDocument only logs.
    The failure is kept on the module and in a small settings file (a crash that takes KOReader down with it is
    still there on the next start). When the file manager comes back, a failure on one of OUR chapters brings up a
    dialog: what failed, whether the file itself is a whole zip (uchi/zip.verify), and the ways out -- send a report
    to Uchiyomi, download it again, download it again without joining its spreads, or stream it.

    The report goes to Uchiyomi as notes on the series (the only place the API lets a client write free text), split
    to fit the server's 4000-character limit; each starts with "[kouchiyomi report", so they are easy to find and
    delete afterwards.
--]]

local UIManager = require("ui/uimanager")
local logger = require("logger")

local OpenGuard = {
    failure = nil,      -- { file, kind = "crash"|"engine", error, traceback, at, offered }
    opening = nil,      -- the file doShowReader is working on, while it does
}

local STORE = "kouchiyomi_open_failure.lua"
local FRESH = 30 * 60        -- an older failure is not brought up unasked
local NOTE_MAX = 3900        -- the server takes up to 4000 per note
local MAX_NOTES = 8

local function store()
    local DataStorage = require("datastorage")
    return require("luasettings"):open(DataStorage:getSettingsDir() .. "/" .. STORE)
end

local function persist(f)
    pcall(function()
        local s = store()
        s:saveSetting("failure", f)
        s:flush()
    end)
end

local function load_persisted()
    local ok, f = pcall(function() return store():readSetting("failure") end)
    return ok and type(f) == "table" and f or nil
end

function OpenGuard.record(file, kind, err, traceback)
    local f = {
        file = file, kind = kind, error = tostring(err or "?"), traceback = traceback,
        at = os.time(), offered = false,
    }
    OpenGuard.failure = f
    persist(f)
    logger.warn("kouchiyomi: could not open", file, kind, f.error)
    return f
end

function OpenGuard.clear()
    OpenGuard.failure = nil
    persist(nil)
end

--- The failure on record, from memory or from the last run.
function OpenGuard.current()
    if not OpenGuard.failure then OpenGuard.failure = load_persisted() end
    return OpenGuard.failure
end

function OpenGuard.install()
    if OpenGuard.installed then return end
    OpenGuard.installed = true

    local ok_r, ReaderUI = pcall(require, "apps/reader/readerui")
    if ok_r and type(ReaderUI) == "table" and type(ReaderUI.doShowReader) == "function" then
        local orig = ReaderUI.doShowReader
        ReaderUI.doShowReader = function(this, file, provider, seamless, ...)
            OpenGuard.opening = file
            local tb
            -- LuaJIT can yield across xpcall, which matters here: a password-protected document waits in this
            -- coroutine for the password.
            local ok, err = xpcall(function(...) return orig(this, file, provider, seamless, ...) end,
                function(e) tb = debug.traceback(tostring(e), 2); return e end, ...)
            OpenGuard.opening = nil
            if not ok then
                OpenGuard.record(file, "crash", err, tb)
                error(err, 0)
            end
            if OpenGuard.failure and OpenGuard.failure.file == file and OpenGuard.failure.kind ~= "engine" then
                -- opened fine this time: the old failure is history
                OpenGuard.clear()
            end
        end
    end

    local ok_d, DocumentRegistry = pcall(require, "document/documentregistry")
    if ok_d and type(DocumentRegistry) == "table" and type(DocumentRegistry.openDocument) == "function" then
        local orig = DocumentRegistry.openDocument
        DocumentRegistry.openDocument = function(this, file, provider, ...)
            local doc = orig(this, file, provider, ...)
            if not doc and file and OpenGuard.opening == file then
                local reason = "the reading engine refused the file"
                pcall(function()
                    local p = provider or this:getProvider(file)
                    if not p then reason = "no reading engine for this file type"; return end
                    local ok2, d = pcall(p.new, p, { file = file })
                    if ok2 then
                        reason = reason .. " (it opened on a second try)"
                        pcall(function() d:close() end)
                    else
                        reason = tostring(d)
                    end
                end)
                OpenGuard.record(file, "engine", reason)
            elseif doc and OpenGuard.failure and OpenGuard.failure.file == file and OpenGuard.opening == file then
                OpenGuard.clear()
            end
            return doc
        end
    end
end

-- ---------------------------------------------------------------------------
-- What we know about the chapter
-- ---------------------------------------------------------------------------

local function book_id_for(plugin, file)
    local id = plugin.settings.matched_books_cache and plugin.settings.matched_books_cache[file]
    if id then return id end
    local ok, sid = pcall(function() return require("uchi/sidecar").readBookId(file) end)
    return ok and sid or nil
end

function OpenGuard.isOurs(plugin, file)
    if not file then return false end
    if book_id_for(plugin, file) then return true end
    return plugin.sync and plugin.sync:isUnderDownloadDir(file) or false
end

local function sidecar_summary(file)
    local out = {}
    pcall(function()
        local ds = require("uchi/sidecar").openDocSettings(file, false)
        if not ds or not ds.data then return end
        local keys = {}
        for k, v in pairs(ds.data) do
            if type(v) ~= "table" then table.insert(keys, k) end
        end
        table.sort(keys)
        for _i, k in ipairs(keys) do table.insert(out, k .. "=" .. tostring(ds.data[k])) end
    end)
    return #out > 0 and table.concat(out, ", ") or "(no sidecar)"
end

--[[
    What crash.log says, newest last: the lines that name this chapter, every KOReader start (a restart in between
    is a reset or a crash), and the very end of the log. Read from its last 512 KB.
--]]
local function crash_log_excerpt(file, max_chars)
    local DataStorage = require("datastorage")
    for _i, path in ipairs({ DataStorage:getDataDir() .. "/crash.log", "crash.log" }) do
        local f = io.open(path, "rb")
        if f then
            local size = f:seek("end") or 0
            f:seek("set", math.max(0, size - 512 * 1024))
            local data = f:read("*a") or ""
            f:close()
            local name = tostring(file):match("([^/]+)$") or tostring(file)
            local folder = tostring(file):match("([^/]+)/[^/]+$")
            local wanted = name:gsub("%.[^.]+$", "")
            local hits = {}
            for line in data:gmatch("[^\n]+") do
                local about_it = line:find(wanted, 1, true) and (not folder or line:find(folder, 1, true))
                if about_it or line:find("[*] Current time", 1, true) or line:find("doShowReader coroutine crashed", 1, true)
                    or line:find("ZzZ", 1, true) or line:find("Kobo suspend: going to sleep", 1, true) then
                    table.insert(hits, line)
                end
            end
            -- keep the newest of them
            local picked, used = {}, 0
            for i = #hits, 1, -1 do
                used = used + #hits[i] + 1
                if used > max_chars / 2 then break end
                table.insert(picked, 1, hits[i])
            end
            local tail = data:sub(-math.floor(max_chars / 2))
            tail = tail:gsub("^[^\n]*\n", "")
            return path, string.format("%d bytes; lines about this chapter, KOReader starts and sleeps:\n%s\n--- end of log:\n%s",
                size, table.concat(picked, "\n"), tail)
        end
    end
    return nil, "(no crash.log found)"
end

--- Other chapters in the download folder that are empty files (the same failure, waiting to happen).
local function empty_chapters(plugin, limit)
    local out = {}
    pcall(function()
        local lfs = require("libs/libkoreader-lfs")
        local root = plugin.getDownloadDir and plugin:getDownloadDir()
        if not root then return end
        local function scan(dir, depth)
            for entry in lfs.dir(dir) do
                if #out >= limit then return end
                if entry ~= "." and entry ~= ".." then
                    local p = dir .. "/" .. entry
                    local a = lfs.attributes(p)
                    if a and a.mode == "directory" and depth < 2 and not entry:match("%.sdr$") then
                        scan(p, depth + 1)
                    elseif a and a.mode == "file" and entry:lower():match("%.cbz$") and (a.size or 0) == 0 then
                        table.insert(out, p:sub(#root + 2) .. " (" .. os.date("%m-%d %H:%M", a.modification) .. ")")
                    end
                end
            end
        end
        scan(root, 0)
    end)
    return out
end

--- The whole report, as plain text.
function OpenGuard.reportText(plugin, f)
    local Zip = require("uchi/zip")
    local lines = {}
    local function add(s) table.insert(lines, s) end
    local meta_ok, meta = pcall(dofile, plugin.path .. "/_meta.lua")
    local rev = "?"
    pcall(function() rev = require("version"):getCurrentRevision() end)
    local model = "?"
    pcall(function() model = require("device").model or "?" end)
    add("kouchiyomi report " .. os.date("%Y-%m-%d %H:%M:%S"))
    add("plugin " .. tostring(meta_ok and meta and meta.version or "?") .. ", KOReader " .. tostring(rev) .. ", device " .. tostring(model))
    local mem = io.open("/proc/meminfo", "r")
    if mem then
        local t = mem:read("*a") or ""; mem:close()
        add("memory: " .. (t:match("MemAvailable:%s*(%d+ kB)") or t:match("MemFree:%s*(%d+ kB)") or "?") .. " available of " .. (t:match("MemTotal:%s*(%d+ kB)") or "?"))
    end
    add("")
    add("File: " .. tostring(f.file))
    add("Uchiyomi book: " .. tostring(book_id_for(plugin, f.file)))
    add("When: " .. os.date("%Y-%m-%d %H:%M:%S", f.at or os.time()))
    add("What failed: " .. (f.kind == "crash" and "a Lua error while the reader was opening"
        or f.kind == "engine" and "the reading engine would not open the file" or tostring(f.kind)))
    add("Error: " .. tostring(f.error))
    if f.traceback then add("Traceback:\n" .. f.traceback) end
    add("")
    local ok, msg, det = Zip.verify(f.file)
    add("File check: " .. (ok and "OK, " or "PROBLEM, ") .. tostring(msg))
    pcall(function()
        local a = require("libs/libkoreader-lfs").attributes(f.file)
        if a then add("File modified: " .. os.date("%Y-%m-%d %H:%M:%S", a.modification) .. ", size " .. tostring(a.size)) end
    end)
    local names = {}
    for _i, e in ipairs(det and det.entries or {}) do table.insert(names, e.name .. " " .. e.size) end
    if #names > 0 then add("Entries: " .. table.concat(names, "; ")) end
    add("Sidecar: " .. sidecar_summary(f.file))
    add("")
    local dok, dtext = pcall(plugin.diagnosticsText, plugin)
    add("Diagnostics:\n" .. (dok and dtext or ("(failed: " .. tostring(dtext) .. ")")))
    add("")
    local empties = empty_chapters(plugin, 40)
    add("Other empty chapter files: " .. (#empties > 0 and table.concat(empties, "; ") or "none"))
    add("")
    local path, excerpt = crash_log_excerpt(f.file, 12000)
    add("crash.log" .. (path and (" (" .. path .. ")") or "") .. ": " .. excerpt)
    return table.concat(lines, "\n")
end

--- Split `text` into pieces of at most `max` characters, at line ends where there is one.
function OpenGuard.chunks(text, max)
    local out, pos = {}, 1
    while pos <= #text do
        local stop = math.min(#text, pos + max - 1)
        if stop < #text then
            local nl = text:sub(pos, stop):match(".*()\n")
            if nl and nl > max / 2 then stop = pos + nl - 1 end
        end
        table.insert(out, text:sub(pos, stop))
        pos = stop + 1
    end
    return out
end

--- Send the report as notes on the chapter's series. Returns count sent, or nil, err.
function OpenGuard.sendReport(plugin, f)
    local _ = plugin.i18n._
    if not plugin.api then return nil, _("Uchiyomi is not configured.") end
    local book_id = book_id_for(plugin, f.file)
    local series_id = plugin.sync:getSeriesIdForDoc(f.file)
    if not series_id and book_id then
        local b = plugin.api:get_book(book_id)
        series_id = type(b) == "table" and b.seriesId or nil
    end
    if not series_id then return nil, _("Could not tell which series this chapter belongs to.") end
    local text = OpenGuard.reportText(plugin, f)
    local parts = OpenGuard.chunks(text, NOTE_MAX - 40)
    if #parts > MAX_NOTES then
        parts = { unpack(parts, 1, MAX_NOTES) }
        parts[MAX_NOTES] = parts[MAX_NOTES] .. "\n[report cut short]"
    end
    local stamp = os.date("%Y-%m-%d %H:%M")
    for i, part in ipairs(parts) do
        local body = string.format("[kouchiyomi report %d/%d %s]\n%s", i, #parts, stamp, part)
        local res, err, code = plugin.api:post_note(series_id, book_id, body)
        if not res and code == 404 and book_id then
            -- the chapter is gone or not of this series any more: the series alone still takes the note
            book_id = nil
            res, err = plugin.api:post_note(series_id, nil, body)
        end
        if not res then return nil, err end
    end
    return #parts
end

-- ---------------------------------------------------------------------------
-- The dialog
-- ---------------------------------------------------------------------------

local function open_path(path)
    UIManager:nextTick(function()
        require("apps/reader/readerui"):showReader(path)
    end)
end

local function with_book(plugin, f, fn)
    local _ = plugin.i18n._
    local id = book_id_for(plugin, f.file)
    if not id then plugin:notify(_("This file is not linked to a Uchiyomi chapter."), "error"); return end
    if not plugin.api then plugin:notify(_("Uchiyomi is not configured."), "error"); return end
    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(function()
        local book, err = plugin.api:get_book(id)
        if type(book) ~= "table" then
            plugin:notify(plugin.i18n.T(_("Could not reach Uchiyomi: %1"), tostring(err)), "error")
            return
        end
        fn(book)
    end)
end

local function download_again(plugin, f, no_join)
    with_book(plugin, f, function(book)
        OpenGuard.clear()
        plugin.sync:deleteDownloadedFile(f.file, false)
        book.__no_join = no_join or nil
        plugin.sync:downloadBook(book, book.seriesTitle, open_path)
    end)
end

function OpenGuard.showDialog(plugin, f)
    local _ = plugin.i18n._
    local T = plugin.i18n.T
    f = f or OpenGuard.current()
    if not f then
        plugin:notify(_("No chapter has failed to open."), "info")
        return
    end
    if f.kind ~= "manual" then
        f.offered = true
        persist(f)
    end
    local ok_v, msg = require("uchi/zip").verify(f.file)
    local name = tostring(f.file):match("([^/]+)$") or tostring(f.file)
    local series = tostring(f.file):match("([^/]+)/[^/]+$")
    local what = f.kind == "crash" and _("Something went wrong while it was opening:")
        or _("KOReader's reading engine would not open the file:")
    local first_line = tostring(f.error):match("^[^\n]*") or ""
    if #first_line > 160 then first_line = first_line:sub(1, 160) .. "..." end
    local title = T(_("%1 could not be opened."), (series and (series .. " - ") or "") .. name)
        .. "\n\n" .. what .. "\n" .. first_line
        .. "\n\n" .. (ok_v and T(_("The file itself looks whole (%1)."), msg) or T(_("The file is damaged: %1"), msg))

    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function close() if dialog then UIManager:close(dialog) end end
    dialog = ButtonDialog:new{
        title = title,
        title_align = "left",
        buttons = {
            { { text = _("Send report to Uchiyomi"), callback = function()
                close()
                local NetworkMgr = require("ui/network/manager")
                NetworkMgr:runWhenOnline(function()
                    local n, err = OpenGuard.sendReport(plugin, f)
                    if n then
                        plugin:notify(T(_("Report sent: %1 note(s) on the series in Uchiyomi."), n), "info")
                    else
                        plugin:notify(T(_("Could not send the report: %1"), tostring(err)), "error")
                    end
                end)
            end } },
            { { text = _("Download again"), callback = function() close(); download_again(plugin, f, false) end },
              { text = _("Download without joining spreads"), callback = function() close(); download_again(plugin, f, true) end } },
            { { text = _("Stream it"), callback = function()
                close()
                with_book(plugin, f, function(book) plugin.stream:open(book) end)
            end },
              { text = _("Details"), callback = function()
                local TextViewer = require("ui/widget/textviewer")
                UIManager:show(TextViewer:new{ title = _("Why the chapter did not open"), text = OpenGuard.reportText(plugin, f) })
            end } },
            { { text = _("Forget it"), callback = function() close(); OpenGuard.clear() end },
              { text = _("Close"), callback = close } },
        },
    }
    UIManager:show(dialog)
end

--- Called as the plugin starts (reader or file manager): bring up a fresh failure on one of our chapters, once.
function OpenGuard.offer(plugin)
    local f = OpenGuard.current()
    if not f or f.offered then return end
    if os.time() - (f.at or 0) > FRESH then return end
    if not OpenGuard.isOurs(plugin, f.file) then return end
    -- Only from the file manager: the reader that comes up next may be the very chapter, opening fine this time.
    if plugin.ui and plugin.ui.document then return end
    UIManager:scheduleIn(1, function()
        local cur = OpenGuard.current()
        if cur and not cur.offered then OpenGuard.showDialog(plugin, cur) end
    end)
end

--- For the menu: the failure on record, or a report on the chapter that is open now.
function OpenGuard.reportFromMenu(plugin)
    local f = OpenGuard.current()
    if f then return OpenGuard.showDialog(plugin, f) end
    local file = plugin.ui and plugin.ui.document and plugin.ui.document.file
    local _ = plugin.i18n._
    if not file then
        plugin:notify(_("No chapter has failed to open. Open the chapter you want to report, then try again."), "info")
        return
    end
    OpenGuard.showDialog(plugin, { file = file, kind = "manual", error = _("reported by hand"), at = os.time() })
end

return OpenGuard
