--[[
    Reading-progress sync, downloads and offline library for kouchiyomi.

    Model: a downloaded chapter file is bound to an Uchiyomi book id through
    its sidecar (see uchi/sidecar.lua). Progress is pushed on our own triggers
    (page turns, close, suspend) and pulled when a chapter is opened or Wi-Fi
    comes back. When offline, the latest state per book is buffered and
    flushed later; Uchiyomi's own progress wins ties and is never regressed.
--]]

local logger = require("logger")
local UIManager = require("ui/uimanager")
local Sidecar = require("uchi/sidecar")
local Adult = require("uchi/adult")
local Labels = require("uchi/labels")
local ChapterEnd = require("uchi/chapter_end")
local Shuffle = require("uchi/shuffle")
local Whole = require("uchi/wholenum")
local FFIUtil = require("ffi/util")

local Sync = {}

-- Background downloads outlive a plugin instance (the reader is re-created
-- for every document), so they live on the class: book_id -> job.
Sync.jobs = {}
Sync.live = nil   -- the most recently created plugin instance

-- Also on the class, and for the same reason: these outlive the plugin
-- instance that sets them, because they are read by the instance created for
-- the NEXT document. pending_goto_page is the page to land on once it opens
-- (nil = wherever it would open anyway), pending_goto_last its "the last page,
-- whatever number that is" form.
Sync.pending_goto_page = nil
Sync.pending_goto_last = nil
Sync.pending_goto_path = nil
Sync.pending_goto_ts = nil

--[[
    "Open this file at page N" (or at its last page). On the class, because the instance that asks is gone by the
    time the document is ready. Tied to the file and good for a minute: opening the document that is already open
    does nothing in KOReader, so an unclaimed request used to wait for whatever opened next -- a novel jumping to
    page 40, an unrelated chapter landing on its last page and being marked read (2026-12-12 audit).
--]]
function Sync.requestGoto(path, page)
    Sync.pending_goto_page = page ~= "last" and page or nil
    Sync.pending_goto_last = page == "last" or nil
    Sync.pending_goto_path = path
    Sync.pending_goto_ts = os.time()
end

--- The request for `path`, if there is one: a page number, "last", or nil. Clears it either way.
function Sync.claimGoto(path)
    local page = Sync.pending_goto_last and "last" or Sync.pending_goto_page
    local for_path, ts = Sync.pending_goto_path, Sync.pending_goto_ts
    Sync.pending_goto_page, Sync.pending_goto_last, Sync.pending_goto_path, Sync.pending_goto_ts = nil, nil, nil, nil
    if page == nil then return nil end
    if for_path and path and for_path ~= path then return nil end
    if ts and os.time() - ts > 60 then return nil end
    return page
end

--- The page the reader is known to be on without having read anything: where the chapter opened, or where the
-- plugin moved it (a goto, a silent pull). Pushes on close/sleep only report reading done after it.
function Sync.setBaseline(plugin, page)
    plugin.position_baseline = tonumber(page)
end

function Sync.movedSinceBaseline(plugin)
    local base = plugin.position_baseline
    if base == nil then return true end
    local ui = plugin.ui
    local cur = ui and ui.view and ui.view.state and ui.view.state.page
    return cur ~= nil and cur ~= base
end

--- The UI to open a file from, asked when the open happens. A ui captured earlier may be a reader that has
-- closed since (the chapter was left while a download finished): openFile on it is an error in a scheduled task,
-- which KOReader does not catch, so it crashed.
function Sync.liveUI(fallback)
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance and RUI.instance.document then return RUI.instance end
    local FM = package.loaded["apps/filemanager/filemanager"]
    if FM and FM.instance then return FM.instance end
    if fallback and (fallback.document or fallback.file_chooser) then return fallback end
    return nil
end

--- Open a downloaded chapter, at a page or "last". The chapter already open just turns to that page.
function Sync.openAt(ui, path, page)
    local RUI = package.loaded["apps/reader/readerui"]
    local open = RUI and RUI.instance and RUI.instance.document and RUI.instance.document.file
    if open and open == path and page then
        local target = page
        if page == "last" then target = RUI.instance.document:getPageCount() end
        UIManager:broadcastEvent(require("ui/event"):new("GotoPage", target))
        return
    end
    if page then Sync.requestGoto(path, page) end
    UIManager:nextTick(function()
        local target = Sync.liveUI(ui)
        if not target then return end
        require("apps/filemanager/filemanagerutil").openFile(target, path)
    end)
end
-- book_id -> target book_id the reader said no to, for as long as the reader
-- runs, so a declined catch-up is not asked again on the next open.
Sync.catchup_declined = {}

function Sync:new(plugin)
    local o = { plugin = plugin }
    Sync.live = plugin
    return setmetatable(o, { __index = self })
end

local function sanitize_filename(name)
    name = tostring(name or ""):gsub('[/%\\%:%*%?%"%<%>%|]', "_"):gsub("%s+$", ""):gsub("^%s+", "")
    if name == "" then name = "untitled" end
    return name
end
Sync.sanitize_filename = sanitize_filename

local function book_title(book)
    local title = (book.metadata and book.metadata.title) or book.name or book.id or "Untitled"
    -- Without the series it leads with ("Blue Box - Chapter 211" is "Chapter 211" in the "Blue Box" folder): the name a
    -- downloaded file gets, the one a dialog shows, and the one a file already on the device is matched by.
    return Labels.stripSeries(tostring(title), book.seriesTitle)
end
Sync.book_title = book_title

-- ---------------------------------------------------------------------------
-- File <-> book binding
-- ---------------------------------------------------------------------------

function Sync:getOrMatchBook(filepath)
    if not filepath then return nil end
    local cached = self.plugin.settings.matched_books_cache[filepath]
    if cached then return cached end
    local id = Sidecar.readBookId(filepath)
    if id then
        self.plugin.settings.matched_books_cache[filepath] = id
        self.plugin:saveSettings()
        return id
    end
    return nil, "Not linked"
end

--- True when a file lives inside the plugin's download folder.
function Sync:isUnderDownloadDir(filepath)
    if not filepath then return false end
    local dir = self.plugin.settings.download_dir
    if not dir or dir == "" then
        local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
        if not home or home == "" then return false end
        dir = home .. "/Uchiyomi"
    end
    dir = dir:gsub("/+$", "")
    return filepath:sub(1, #dir + 1) == dir .. "/"
end

local function norm_name(s)
    s = sanitize_filename(tostring(s or "")):lower():gsub("%s+", " ")
    return s
end

--- Best effort: bind a file that reached the device outside the plugin
-- (syncthing, USB, another client) to its Uchiyomi chapter. The parent
-- folder is matched against series titles, the file name against chapter
-- titles, then against chapter numbers. Returns the book id, or nil, reason.
function Sync:autoLinkFile(filepath)
    if not self.plugin.api or not filepath then return nil, "not configured" end
    local dir, fname = filepath:match("^(.*)/([^/]+)$")
    if not fname then return nil, "no file name" end
    local stem = fname:gsub("%.%w+$", "")
    local folder = dir and dir:match("([^/]+)$") or ""
    if folder == "" then return nil, "no series folder" end

    local res, err = self.plugin.api:search_series(folder, 0, 20)
    if type(res) ~= "table" then return nil, "series search failed: " .. tostring(err) end
    local list = res.content or res
    local candidates = {}
    for _i, s in ipairs(list) do
        if s.id and norm_name((s.metadata and s.metadata.title) or s.name) == norm_name(folder) then
            table.insert(candidates, s)
        end
    end
    if #candidates == 0 and #list == 1 and list[1].id then candidates[1] = list[1] end
    if #candidates == 0 then return nil, "no series on the server is called '" .. folder .. "'" end

    local want_num = tonumber(stem:match("(%d+%.?%d*)%s*$") or stem:match("[Cc]h%a*%.?%s*(%d+%.?%d*)"))
    for _i, series in ipairs(candidates) do
        local books = self.plugin.api:get_all_series_books(series.id) or {}
        local by_title, by_number, number_hits = nil, nil, 0
        for _j, b in ipairs(books) do
            if norm_name(book_title(b)) == norm_name(stem) or norm_name(b.name) == norm_name(stem)
                or norm_name(book_title(b)) == norm_name(Labels.stripSeries(stem, folder)) then
                by_title = b
                break
            end
            local n = tonumber(b.metadata and b.metadata.number) or tonumber(b.number)
            if want_num and n and n == want_num then
                by_number = b
                number_hits = number_hits + 1
            end
        end
        local book = by_title or (number_hits == 1 and by_number) or nil
        if book then
            local s_title = (series.metadata and series.metadata.title) or series.name
            book.seriesTitle = (book.seriesTitle and book.seriesTitle ~= "") and book.seriesTitle or s_title
            self.plugin.settings.matched_books_cache[filepath] = book.id
            self.plugin:saveSettings()
            pcall(Sidecar.saveBookMetadata, filepath, book, s_title, series)
            logger.info("kouchiyomi: auto-linked", filepath, "->", book.id)
            return book.id, book
        end
    end
    return nil, "no chapter matching '" .. stem .. "' in " .. tostring((candidates[1].metadata and candidates[1].metadata.title) or candidates[1].name)
end

function Sync:getLocalPathForBookId(book_id)
    if not book_id then return nil end
    local target = tostring(book_id)
    local lfs = require("libs/libkoreader-lfs")
    for path, mid in pairs(self.plugin.settings.matched_books_cache or {}) do
        if tostring(mid) == target and lfs.attributes(path, "mode") == "file" then
            return path
        end
    end
    return nil
end

--- Manually link the open document to a chapter, by searching the server.
function Sync:matchCurrentBook()
    local doc = self.plugin.ui and self.plugin.ui.document
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    if not doc or not doc.file then
        self.plugin:notify(_("No open book to match."), "error")
        return
    end
    if not self.plugin.api then
        self.plugin:notify(_("Uchiyomi is not configured."), "error")
        return
    end
    local filepath = doc.file
    local filename = filepath:match("([^/\\]+)$") or filepath
    local parent_dir = filepath:match("([^/\\]+)[/\\][^/\\]+$") or ""
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Search Uchiyomi for the series"),
        input = parent_dir ~= "" and parent_dir or filename:gsub("%.%w+$", ""),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local q = dialog:getInputText()
                UIManager:close(dialog)
                self:_pickSeriesThenBook(filepath, q)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Sync:_pickSeriesThenBook(filepath, query)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local ButtonDialog = require("ui/widget/buttondialog")
    local res = self.plugin.api:search_series(query, 0, 10)
    local content = res and res.content or {}
    if #content == 0 then
        self.plugin:notify(_("No matching series found."), "error")
        return
    end
    local dialog
    local buttons = {}
    for _i, s in ipairs(content) do
        table.insert(buttons, { {
            text = s.name or (s.metadata and s.metadata.title) or s.id,
            callback = function()
                UIManager:close(dialog)
                self:_pickBook(filepath, s)
            end,
        } })
    end
    table.insert(buttons, { { text = _("Cancel"), callback = function() UIManager:close(dialog) end } })
    dialog = ButtonDialog:new{ title = _("Select the series"), buttons = buttons }
    UIManager:show(dialog)
end

function Sync:_pickBook(filepath, series)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local ButtonDialog = require("ui/widget/buttondialog")
    local books = self.plugin.api:get_all_series_books(series.id) or {}
    if #books == 0 then
        self.plugin:notify(_("That series has no chapters on the server."), "error")
        return
    end
    local page_size = 10
    local total_pages = math.ceil(#books / page_size)
    local dialog
    local function showPage(pn)
        local buttons = {}
        for i = (pn - 1) * page_size + 1, math.min(pn * page_size, #books) do
            local book = books[i]
            table.insert(buttons, { {
                text = book_title(book),
                callback = function()
                    UIManager:close(dialog)
                    self.plugin.settings.matched_books_cache[filepath] = book.id
                    self.plugin:saveSettings()
                    pcall(Sidecar.saveBookMetadata, filepath, book, series.name, series)
                    self.plugin:notify(T(_("Linked to: %1"), book_title(book)), "info")
                    if self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file == filepath then
                        self.plugin.current_book_id = book.id
                        self:pullProgress(self.plugin.ui, false)
                        if self.plugin.bookmarks then self.plugin.bookmarks:syncOpenDocument(self.plugin.ui) end
                    end
                end,
            } })
        end
        local nav = {}
        if pn > 1 then table.insert(nav, { text = "<< " .. _("Prev"), callback = function() UIManager:close(dialog); showPage(pn - 1) end }) end
        if pn < total_pages then table.insert(nav, { text = _("Next") .. " >>", callback = function() UIManager:close(dialog); showPage(pn + 1) end }) end
        if #nav > 0 then table.insert(buttons, nav) end
        table.insert(buttons, { { text = _("Cancel"), callback = function() UIManager:close(dialog) end } })
        local title = _("Select the chapter")
        if total_pages > 1 then title = title .. " (" .. pn .. "/" .. total_pages .. ")" end
        dialog = ButtonDialog:new{ title = title, buttons = buttons }
        UIManager:show(dialog)
    end
    showPage(1)
end

function Sync:unlinkCurrentBook()
    local doc = self.plugin.ui and self.plugin.ui.document
    local _ = self.plugin.i18n._
    if not doc or not doc.file then
        self.plugin:notify(_("No open book to unlink."), "error")
        return
    end
    self.plugin.settings.matched_books_cache[doc.file] = nil
    self.plugin:saveSettings()
    Sidecar.clearBookId(doc.file)
    self.plugin.current_book_id = nil
    self.plugin:notify(_("Unlinked from Uchiyomi."), "info")
end

-- ---------------------------------------------------------------------------
-- Progress: pull
-- ---------------------------------------------------------------------------

local function current_page(ui)
    return ui.view and ui.view.state and ui.view.state.page or 1
end

local function page_count(ui)
    return (ui.view and ui.view.state and ui.view.state.page_count)
        or (ui.document and ui.document.getPageCount and ui.document:getPageCount())
        or current_page(ui)
end

function Sync:isDocMarkedComplete(ui, status_only)
    if not ui or not ui.doc_settings then return false end
    local summary = ui.doc_settings:readSetting("summary")
    if type(summary) == "table" and summary.status == "complete" then return true end
    if status_only then return false end
    local pct = ui.doc_settings:readSetting("percent_finished")
    return type(pct) == "number" and pct >= 1
end

function Sync:markOpenDocUnread(ui)
    if not ui or not ui.doc_settings then return end
    local summary = ui.doc_settings:readSetting("summary")
    if type(summary) == "table" and summary.status == "complete" then
        summary.status = "reading"
        summary.modified = os.date("%Y-%m-%d", os.time())
        ui.doc_settings:saveSetting("summary", summary)
    end
end

function Sync:markOpenDocComplete(ui)
    if not ui or not ui.doc_settings then return end
    local summary = ui.doc_settings:readSetting("summary") or {}
    if summary.status ~= "complete" then
        summary.status = "complete"
        summary.modified = os.date("%Y-%m-%d", os.time())
        ui.doc_settings:saveSetting("summary", summary)
        pcall(function()
            local BookList = require("ui/widget/booklist")
            BookList.setBookInfoCacheProperty(ui.document.file, "status", "complete")
        end)
    end
end

--- How to name where the server is: "Ch. 12, page 8 of 20".
local function position_label(i18n, book, page, total)
    local _, T = i18n._, i18n.T
    local label = Labels.chapter(book)
    if not page then return label end
    if total and total > 0 then return T(_("%1, page %2 of %3"), label, page, total) end
    return T(_("%1, page %2"), label, page)
end

--- Pull server progress for the open document and reconcile with the local
-- position according to the configured strategies. `prefetched` is the book
-- DTO when the caller already has it (syncOnOpen asks the server once and
-- feeds both halves of the open-time sync).
function Sync:pullProgress(ui, is_manual, prefetched)
    if not self.plugin.settings.sync_progress then return false end
    if not self.plugin.api or not ui or not ui.document then return false end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    if not book_id then
        if is_manual then self.plugin:notify(_("This book is not linked to Uchiyomi. Use 'Link current book' first."), "error") end
        return false
    end

    local function do_pull()
        local progress, err, prefetched_book
        if type(prefetched) == "table" and tostring(prefetched.id) == tostring(book_id) then
            progress = prefetched.readProgress or false
            prefetched_book = prefetched
            prefetched = nil   -- a retry (offline, then Wi-Fi) asks for itself
        else
            progress, err, prefetched_book = self.plugin.api:get_read_progress(book_id)
        end
        if progress == nil then
            if is_manual then self.plugin:notify(T(_("Could not fetch progress: %1"), tostring(err)), "error") end
            return false
        end
        if type(progress) ~= "table" then
            if is_manual then self.plugin:notify(_("No progress recorded on the server yet."), "info") end
            return true
        end
        -- A shuffle read may be going through a finished series again: "read" must not throw it to the last page.
        if progress.completed and not is_manual and prefetched_book and Shuffle.isActive(self.plugin, prefetched_book.seriesId) then
            return true
        end
        local total = page_count(ui)
        local cur = current_page(ui)
        local remote = tonumber(progress.page) or 0
        if progress.completed then
            self:markOpenDocComplete(ui)
            if remote == 0 then remote = total end
        elseif self:isDocMarkedComplete(ui, true)
            and not (self.plugin.settings.offline_progress_buffer or {})[tostring(book_id)] then
            -- Uchiyomi keeps "read" once set, so "not read" there means it was marked unread (or never finished
            -- there and nothing of ours is waiting to say otherwise): the device follows, or its next push
            -- would mark it read again.
            self:markOpenDocUnread(ui)
        end
        if remote <= 0 or remote == cur then
            if is_manual then self.plugin:notify(_("Already at the server position."), "info") end
            return true
        end
        local strategy, text
        if remote > cur then
            strategy = self.plugin.settings.sync_forward or "silent"
            text = T(_("Uchiyomi is further along (page %1 of %2). Jump there?"), remote, total)
        else
            -- Never asks: being behind the server's page is usually just a phone that has not caught up. A
            -- saved "prompt" from before this was removed counts as "ignore".
            strategy = self.plugin.settings.sync_backward
            if strategy ~= "silent" then strategy = "disable" end
        end
        if strategy == "disable" then return true end
        local Event = require("ui/event")
        if strategy == "silent" then
            UIManager:broadcastEvent(Event:new("GotoPage", remote))
            self.plugin.last_pushed_page = remote
            Sync.setBaseline(self.plugin, remote)
            -- As BookOrbit does after following the server silently: say where the page went.
            require("uchi/progress_sheet").toast(self.plugin, T(_("Now at page %1, from Uchiyomi"), remote))
        else
            local function jump()
                UIManager:broadcastEvent(Event:new("GotoPage", remote))
                self.plugin.last_pushed_page = remote
                Sync.setBaseline(self.plugin, remote)
                require("uchi/progress_sheet").toast(self.plugin, T(_("Now at page %1"), remote))
            end
            if Sync.pull_dialog and UIManager:isWidgetShown(Sync.pull_dialog) then return true end
            -- BookOrbit's progress sheet when it is installed (uchi/progress_sheet), else a ConfirmBox.
            local book = type(prefetched_book) == "table" and prefetched_book or nil
            local chapter = book and Labels.chapter(book) or nil
            local function at(page)
                return chapter and position_label(self.plugin.i18n, book, page, total) or T(_("page %1 of %2"), page, total)
            end
            local api = self.plugin.api
            local series_id = self:getSeriesIdForDoc(filepath, book)
            Sync.pull_dialog = require("uchi/progress_sheet").show(self.plugin, {
                title = (book and book.seriesTitle) or chapter or _("This chapter"),
                sub = book and Labels.subtitle(book, book.seriesTitle) or nil,
                cover = series_id and require("uchi/cache").existingCoverPath("series", series_id) or nil,
                here = at(cur),
                there = at(remote),
                fetch_seen = function()
                    local was_fast, was_dead = api.fast, api.fast_dead
                    api.fast, api.fast_dead = true, false
                    local ok, seen = pcall(api.get_position_seen, api, book_id)
                    api.fast, api.fast_dead = was_fast, was_dead
                    return ok and seen or nil
                end,
                chip = _("Uchiyomi is further ahead"),
                jump_label = T(_("Jump to page %1"), remote),
                setting_label = _("When Uchiyomi is further ahead"),
                setting_value = self:strategyLabel(strategy),
                on_jump = jump,
                on_settings = function() self:openProgressSettings() end,
            })
            if not Sync.pull_dialog then
                local ConfirmBox = require("ui/widget/confirmbox")
                Sync.pull_dialog = ConfirmBox:new{ text = text, ok_text = _("Jump"), cancel_text = _("Stay here"), ok_callback = jump }
                UIManager:show(Sync.pull_dialog)
            end
        end
        return true
    end

    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        if is_manual then
            NetworkMgr:willRerunWhenOnline(do_pull)
        end
        return false
    end
    return do_pull()
end

-- ---------------------------------------------------------------------------
-- Catching up with the rest of the series
-- ---------------------------------------------------------------------------

--- The series the open document belongs to. The sidecar knows it without the
-- server (it is written at download time); the book DTO is the fallback for a
-- chapter that arrived some other way.
function Sync:getSeriesIdForDoc(filepath, book)
    if type(book) == "table" and book.seriesId then return book.seriesId end
    if not filepath then return nil end
    local ds = Sidecar.openDocSettings(filepath, false)
    local sid = ds and ds:readSetting("uchiyomi_series_id")
    if sid then return sid end
    local cm = Sidecar.loadCustomMetadata(filepath)
    return cm and cm.uchiyomi_series_id or nil
end

--[[
    Uchiyomi is further along in this SERIES: offer to go to that chapter.

    pullProgress only ever moves inside the chapter that is open, so reading
    five chapters on the phone leaves the Kobo opening the old one with nothing
    to say -- its own page is still the page it was. This asks the series-level
    question instead ("where am I in this series?") and opens that chapter, at
    the page it was left on.

    Only forward: an older position on the server is not a reason to close what
    the reader deliberately opened (and turning back past page 1 already walks
    the series backwards).

    Returns true when it took over -- jumped, put a dialog on screen, or the
    reader already said to stay -- and false plus a reason otherwise, so the
    caller can fall back to pullProgress.
--]]
function Sync:promptSeriesCatchUp(ui, is_manual, current_book)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local strategy = self.plugin.settings.sync_series_catchup or "prompt"
    -- Every way this can decline is recorded (Tools > Uchiyomi > Diagnostics).
    local function decline(reason)
        self.plugin.last_catchup = reason
        return false, reason
    end
    if not is_manual then
        if strategy == "disable" then return decline("disabled") end
        if not self.plugin.settings.sync_progress then return decline("progress sync off") end
    end
    if not self.plugin.api or not ui or not ui.document then return decline("no document") end
    -- A streamed chapter is on screen over this one: what is being read is that, so a wake-up or reconnect
    -- must not open this series' further chapter over it.
    if not is_manual then
        local ok, S = pcall(require, "uchi/stream")
        local viewer = ok and type(S) == "table" and S.current_viewer
        if type(viewer) == "table" and not viewer._closed then return decline("streaming another chapter") end
    end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    if not book_id then
        if is_manual then self.plugin:notify(_("This book is not linked to Uchiyomi. Use 'Link current book' first."), "error") end
        return decline("not linked")
    end

    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        if is_manual then NetworkMgr:willRerunWhenOnline(function() self:promptSeriesCatchUp(ui, true) end) end
        return decline("offline")
    end

    if type(current_book) ~= "table" or tostring(current_book.id) ~= tostring(book_id) then
        current_book = self.plugin.api:get_book(book_id)
    end
    -- A shuffle read chose this chapter; "you are further on elsewhere in the series" would undo a reread at once.
    if not is_manual and type(current_book) == "table" and Shuffle.isActive(self.plugin, current_book.seriesId) then
        return decline("shuffle read")
    end
    if type(current_book) ~= "table" then
        -- The server would not say what this chapter is. The sidecar still
        -- knows its number, which is all the forward-only check below needs --
        -- and without it a failed fetch would let a jump go backwards.
        local idx = self:getOfflineBookInfo(filepath).series_index
        current_book = idx and { metadata = { numberSort = idx } } or nil
    end
    local series_id = self:getSeriesIdForDoc(filepath, current_book)
    if not series_id then
        if is_manual then self.plugin:notify(_("Could not work out which series this chapter belongs to."), "error") end
        return decline("no series")
    end

    -- Asked by hand, the whole series is searched so an earlier position can be named.
    local target, source = self.plugin.api:get_series_position(series_id, not is_manual and current_book or nil)
    if type(target) ~= "table" or not target.id then
        if is_manual then self.plugin:notify(_("Uchiyomi has no other position in this series."), "info") end
        return decline(source or "no position")
    end
    if tostring(target.id) == tostring(book_id) then
        -- The chapter that is already open: its page is pullProgress's job, asked by hand too.
        if is_manual then self:pullProgress(ui, true, current_book) end
        return decline("same chapter")
    end
    local API = require("uchi/api")
    if API.chapter_is_after(target, current_book) == false then
        if is_manual then self.plugin:notify(T(_("Uchiyomi is on an earlier chapter (%1)."), Labels.chapter(target)), "info") end
        return decline("behind")
    end
    -- By series, not by open chapter: someone re-reading older chapters should
    -- not be asked again on each one they move on to.
    local declined_key = tostring(series_id) .. ">" .. tostring(target.id)
    if not is_manual and Sync.catchup_declined[declined_key] then
        -- Staying means staying: this chapter's own "further along" prompt, its
        -- last page when the phone has moved on, is the same question asked worse.
        self.plugin.last_catchup = "declined earlier"
        return true
    end

    -- The page within that chapter. Only ever opened opens at its start; finished
    -- is the end of the series (get_series_position), so its last page is the place.
    local total = (target.media and tonumber(target.media.pagesCount)) or nil
    local rp = target.readProgress
    local page
    if type(rp) == "table" then
        local p = rp.completed and (total or tonumber(rp.page) or 0) or tonumber(rp.page) or 0
        if p > 1 and (not total or p <= total) then page = p end
    end

    local lfs = require("libs/libkoreader-lfs")
    local local_path = self:getBookLocalPath(target, target.seriesTitle)
    local on_device = local_path and Sync.usableChapter(local_path, true)

    local function open_at(path)
        -- On the class, not the instance: the plugin is re-created with the new
        -- document, so an instance field would not survive the open.
        Sync.openAt(ui, path, page)
    end
    local function go()
        if on_device then
            open_at(local_path)
        elseif self:isDownloading(target.id) then
            self:openWhenReady(target, local_path, open_at)
        elseif self.plugin:openModeFor(target) == "stream" then
            -- Stream:open reads the server position itself when given no page.
            self.plugin.stream:open(target, page)
        else
            self:downloadBook(target, target.seriesTitle, open_at)
        end
    end

    local where = position_label(self.plugin.i18n, target, page, total)
    if strategy == "silent" and not is_manual then
        self.plugin:notify(T(_("Uchiyomi left off at %1."), where), "info")
        self.plugin.last_catchup = "jumped to " .. where
        go()
        return true
    end

    -- Opening a chapter and Wi-Fi coming up can both ask; one dialog answers both.
    if Sync.catchup_dialog and UIManager:isWidgetShown(Sync.catchup_dialog) then return true end

    local function went()
        self.plugin.last_catchup = "offered " .. where .. "; went there"
        go()
    end
    local function stayed()
        Sync.catchup_declined[declined_key] = true
        self.plugin.last_catchup = "offered " .. where .. "; stayed here"
        -- Staying means staying: no second "further along" prompt for a
        -- page of this chapter.
    end
    local how
    if on_device then how = _("It is on this device.")
    elseif self.plugin:openModeFor(target) == "stream" then how = _("It will be streamed.")
    else how = _("It is not on this device yet and will be downloaded.") end

    -- BookOrbit's progress sheet when it is installed (uchi/progress_sheet).
    local here_book = type(current_book) == "table" and current_book.id and current_book or nil
    local here_label
    if type(current_book) == "table" and current_book.metadata then
        here_label = position_label(self.plugin.i18n, current_book, current_page(ui), page_count(ui))
    else
        here_label = T(_("page %1 of %2"), current_page(ui), page_count(ui))
    end
    local ahead = Sync.chaptersAhead(target, current_book)
    local note = ahead and T(ahead == 1 and _("1 chapter ahead. %2") or _("%1 chapters ahead. %2"), ahead, how) or how
    local series_title = target.seriesTitle or (here_book and here_book.seriesTitle)
    local api = self.plugin.api
    local sheet = require("uchi/progress_sheet").show(self.plugin, {
        title = series_title or Labels.chapter(target),
        sub = here_book and Labels.subtitle(here_book, series_title) or nil,
        cover = require("uchi/cache").existingCoverPath("series", series_id),
        here = here_label,
        there = where,
        fetch_seen = function()
            local was_fast, was_dead = api.fast, api.fast_dead
            api.fast, api.fast_dead = true, false
            local ok, seen = pcall(api.get_position_seen, api, target.id)
            api.fast, api.fast_dead = was_fast, was_dead
            return ok and seen or nil
        end,
        chip = _("Uchiyomi is on a later chapter"),
        jump_label = T(_("Jump to %1"), Labels.chapter(target)),
        note = note,
        setting_label = _("When Uchiyomi is on a later chapter"),
        setting_value = self:strategyLabel(strategy),
        on_jump = went,
        on_stay = stayed,
        on_settings = function() self:openProgressSettings() end,
    })
    if sheet then
        Sync.catchup_dialog = sheet
        return true
    end

    local ConfirmBox = require("ui/widget/confirmbox")
    local text = T(_("Uchiyomi is further along in this series:\n%1\n\nGo there?"), where)
    if not on_device then text = text .. "\n\n" .. how end
    Sync.catchup_dialog = ConfirmBox:new{
        text = text,
        ok_text = _("Go there"),
        cancel_text = _("Stay here"),
        ok_callback = went,
        cancel_callback = stayed,
    }
    UIManager:show(Sync.catchup_dialog)
    return true
end

--- How many chapters `target` is past `current`, by whole chapter numbers (12 -> 17 is 5), or nil when the numbers
-- cannot say (missing, or not ahead). Extras like 16.5 are not counted: it is "about how far", for the sheet's note.
function Sync.chaptersAhead(target, current)
    local function n(b)
        local m = type(b) == "table" and b.metadata
        return m and tonumber(m.numberSort or m.number) or nil
    end
    local a, b = n(target), n(current)
    if not a or not b then return nil end
    local d = math.floor(a) - math.floor(b)
    if d < 1 then return nil end
    return d
end

--- "Ask" / "Jump silently" / "Ignore", for the sheet's settings row.
function Sync:strategyLabel(strategy)
    local _ = self.plugin.i18n._
    if strategy == "silent" then return _("Jump silently") end
    if strategy == "disable" then return _("Ignore") end
    return _("Ask")
end

--- The progress-sync settings on their own, for the sheet's settings row.
function Sync:openProgressSettings()
    local p = self.plugin
    if not (p.menu and p.menu.syncMenu) then return end
    require("uchi/settings_sheet").openItems(p, { title = p.i18n._("Progress sync"), items = p.menu:syncMenu() })
end

--- The whole progress question, for a chapter just opened or for Wi-Fi coming up
-- under one, in the right order and on one book fetch: is the reader's place in this series somewhere else entirely, and if
-- not, is it elsewhere in this chapter?
function Sync:syncOnOpen(ui)
    if not self.plugin.settings.sync_progress then return end
    if not self.plugin.api or not ui or not ui.document then return end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    if not book_id then return end
    local _progress, _err, book = self.plugin.api:get_read_progress(book_id)
    if self:promptSeriesCatchUp(ui, false, book) then return end
    self:pullProgress(ui, false, book)
end

-- ---------------------------------------------------------------------------
-- Progress: push
-- ---------------------------------------------------------------------------

function Sync:bufferOfflineProgress(book_id, page, total_pages, completed)
    if not book_id then return end
    local buf = self.plugin.settings.offline_progress_buffer or {}
    buf[tostring(book_id)] = { page = page, total_pages = total_pages, completed = completed and true or false, ts = os.time() }
    self.plugin.settings.offline_progress_buffer = buf
    self.plugin:saveSettings()
end

function Sync:countOfflineBuffer()
    local n = 0
    for _i in pairs(self.plugin.settings.offline_progress_buffer or {}) do n = n + 1 end
    return n
end

function Sync:_offlineEntryIsAhead(entry, server)
    if type(server) ~= "table" then return true end
    if server.completed then return false end
    if entry.completed then return true end
    return (tonumber(entry.page) or 0) > (tonumber(server.page) or 0)
end

function Sync:flushOfflineProgress(is_manual)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local buf = self.plugin.settings.offline_progress_buffer or {}
    local pending = self:countOfflineBuffer()
    if pending == 0 then
        if is_manual then self.plugin:notify(_("Nothing pending."), "info") end
        return
    end
    if not self.plugin.api then return end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        if is_manual then
            NetworkMgr:willRerunWhenOnline(function() self:flushOfflineProgress(true) end)
        end
        return
    end
    -- One PUT per chapter, stamped with when it was read: Uchiyomi lets a write move the page only when it is
    -- at least as recent as what it has (lib/progress.ts), and keeps "read" once set, so asking first (a GET
    -- each, which this used to do) decided nothing the server does not already decide.
    local flushed, failed, dropped = 0, 0, 0
    for book_id, entry in pairs(buf) do
        local ok, err, code = self.plugin.api:put_progress(book_id, entry.page, entry.completed, false,
            tonumber(entry.ts) and entry.ts * 1000 or nil)
        if ok then
            buf[book_id] = nil
            flushed = flushed + 1
        elseif code == 404 or code == 400 then
            -- The chapter is gone from the server (or the entry is unusable): retrying it on every fifth page
            -- turn, forever, is all keeping it would do.
            buf[book_id] = nil
            dropped = dropped + 1
            logger.warn("kouchiyomi: offline progress dropped for", tostring(book_id), tostring(err))
        else
            failed = failed + 1
            logger.warn("kouchiyomi: offline flush failed for", tostring(book_id), tostring(err))
            -- The server is not answering: the rest would only wait out their own timeouts.
            if not code then break end
        end
    end
    self.plugin.settings.offline_progress_buffer = buf
    self.plugin:saveSettings()
    if is_manual or flushed > 0 then
        local pending = self:countOfflineBuffer()
        if pending > 0 then
            self.plugin:notify(T(_("Synced %1 chapter(s); %2 still pending."), flushed, pending), "error")
        else
            self.plugin:notify(T(_("Synced offline progress for %1 chapter(s)."), flushed), "info")
        end
    end
end

function Sync:markLocalBookComplete(book_id)
    local path = self:getLocalPathForBookId(book_id)
    if not path then return end
    local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
    if path == open_path then return end
    Sidecar.writeLocalProgress(path, nil, nil, true)
end

--- Push the open document's position. Buffers when offline.
function Sync:pushProgressForDocument(ui, from_turn)
    if not self.plugin.settings.sync_progress then return end
    if not self.plugin.api or not ui or not ui.document then return end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    if not book_id then return end
    local cur = current_page(ui)
    local total = page_count(ui)
    -- The last page may be the second of a pair on a landscape screen: it has been seen.
    local completed = cur + require("uchi/dualpage").extraPages(self.plugin) >= total
    -- Marked finished in KOReader by hand: say so, at the page actually reached. Not percent_finished (any
    -- chapter once seen to its end) and not the last page: that re-marked chapters read after Tim marked them
    -- unread elsewhere, and pinned a re-read's page to the end. The server keeps "completed" anyway.
    if not completed and self:isDocMarkedComplete(ui, true) then
        completed = true
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        self:bufferOfflineProgress(book_id, cur, total, completed)
        return
    end
    -- Not from a page turn: opening, closing and reconnecting already flush the buffer, and doing it here made
    -- every fifth turn wait on a request per buffered chapter.
    if not from_turn and next(self.plugin.settings.offline_progress_buffer or {}) then
        self:flushOfflineProgress(false)
    end
    local ok, err = self.plugin.api:put_progress(book_id, cur, completed, false)
    if not ok then
        logger.warn("kouchiyomi: progress push failed:", tostring(err))
        self:bufferOfflineProgress(book_id, cur, total, completed)
    end
end

--- Mark a chapter read/unread on the server (and locally if downloaded).
function Sync:setBookRead(book, read)
    if not self.plugin.api then return false end
    local total = (book.media and book.media.pagesCount) or 0
    local ok, err
    if read then
        ok, err = self.plugin.api:put_progress(book.id, total > 0 and total or 1, true, true)
    else
        ok, err = self.plugin.api:put_progress(book.id, 0, false, true)
    end
    if ok then
        local path = self:getLocalPathForBookId(book.id)
        if path then
            local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
            if path ~= open_path then
                Sidecar.writeLocalProgress(path, read and total or 1, total, read)
            end
        end
    end
    return ok, err
end

-- ---------------------------------------------------------------------------
-- Reconcile every downloaded chapter with the server (server wins)
-- ---------------------------------------------------------------------------

--- For each downloaded, linked chapter that is NOT open, pull the server's
-- progress and bookmarks into the local sidecar. Returns the count changed.
function Sync:reconcileDownloaded(is_manual)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    if not self.plugin.api then return 0 end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        if is_manual then self.plugin:notify(_("Offline: cannot reconcile with Uchiyomi now."), "error") end
        return 0
    end
    -- Anything we recorded offline goes up first so it is not overwritten.
    if next(self.plugin.settings.offline_progress_buffer or {}) then
        self:flushOfflineProgress(false)
    end
    if self.plugin.bookmarks then self.plugin.bookmarks:flushOffline() end

    local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
    local changed = 0
    local server_bookmarks
    for _i, info in ipairs(self:getDownloadedBookInfos()) do
        if info.book_id and info.path ~= open_path then
            local progress, _err, book = self.plugin.api:get_read_progress(info.book_id)
            if book then
                local total = (book.media and book.media.pagesCount) or info.page_count or 0
                if type(progress) == "table" then
                    local rp = tonumber(progress.page) or 0
                    local local_page = info.page or 0
                    if progress.completed ~= info.finished or (rp > 0 and rp ~= local_page) then
                        Sidecar.writeLocalProgress(info.path, rp > 0 and rp or nil, total, progress.completed)
                        changed = changed + 1
                    end
                end
                if self.plugin.bookmarks and self.plugin.settings.sync_bookmarks then
                    local sid = info.series_id or book.seriesId
                    server_bookmarks = server_bookmarks or {}
                    if sid and server_bookmarks[sid] == nil then
                        local all, complete = self.plugin.bookmarks:fetchServerBookmarks(sid)
                        server_bookmarks[sid] = all and { all = all, complete = complete } or false
                    end
                    local got = sid and server_bookmarks[sid]
                    if got then
                        if self.plugin.bookmarks:syncClosedDocument(info.path, info.book_id, got.all[info.book_id] or {}, got.complete) then
                            changed = changed + 1
                        end
                    end
                end
            end
        end
    end
    if is_manual then
        self.plugin:notify(T(_("Reconciled with Uchiyomi: %1 chapter(s) updated."), changed), "info")
    end
    return changed
end

-- ---------------------------------------------------------------------------
-- Downloads
-- ---------------------------------------------------------------------------

function Sync:getBookLocalPath(book, series_title)
    local s_title = series_title or book.seriesTitle
    local raw = tostring((book.metadata and book.metadata.title) or book.name or book.id or "Untitled")
    local function cbz(name)
        name = sanitize_filename(name)
        if not name:lower():match("%.cbz$") then name = name .. ".cbz" end
        return name
    end
    -- Named without the series it leads with: "Blue Box - Chapter 211" is Chapter 211.cbz in the Blue Box folder.
    local title = cbz(Labels.stripSeries(raw, s_title))
    local download_dir = self.plugin:getDownloadDir()
    if not download_dir then return nil end
    if self.plugin.settings.download_to_subfolder and s_title and s_title ~= "" then
        download_dir = download_dir .. "/" .. sanitize_filename(s_title)
    end
    local path = download_dir .. "/" .. title
    -- A chapter downloaded while the title still led with the series keeps the name it was saved under, and counts as
    -- downloaded; otherwise it would be fetched a second time.
    local full = cbz(raw)
    if full ~= title then
        local lfs = require("libs/libkoreader-lfs")
        if lfs.attributes(path, "mode") ~= "file" and lfs.attributes(download_dir .. "/" .. full, "mode") == "file" then
            return download_dir .. "/" .. full, full
        end
    end
    return path, title
end

--[[
    Is the chapter file at `path` there AND readable? A file that is there but empty, or (with `deep`) not a whole
    zip, is removed -- with its sidecar -- and reported as absent, so whoever asked downloads it again instead of
    handing KOReader something it cannot open ("No reader engine for this file or invalid file").

    Why it happens: /mnt/onboard is FAT, and a chapter written shortly before the device froze or was reset can
    come back as an empty file with its sidecar gone (Chainsaw Man 127, 2026-11-28). Downloads are now synced to
    disk (uchi/zip, _finishDownload), but files from before that are still around. `deep` is a few small reads
    (uchi/zip.verify); it is used where a chapter is about to be opened, the size check everywhere else.
--]]
function Sync.usableChapter(path, deep)
    if not path then return false end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local bad
    if tonumber(lfs.attributes(path, "size")) == 0 then
        bad = "empty file"
    elseif deep and path:lower():match("%.cbz$") then
        local ok, msg = require("uchi/zip").verify(path)
        if not ok then bad = msg end
    end
    if not bad then return true end
    logger.warn("kouchiyomi: unusable chapter file removed so it is downloaded again:", path, bad)
    os.remove(path)
    pcall(function()
        local live = Sync.live
        local s = live and (live.sync or Sync:new(live))
        if s then
            s:purgeSidecar(path)
            if live.settings.downloaded_books then live.settings.downloaded_books[path] = nil end
        end
    end)
    return false
end

function Sync:isBookDownloaded(book)
    local path = self:getBookLocalPath(book, book.seriesTitle)
    if not path then return false end
    return Sync.usableChapter(path)
end

function Sync:getNextUnreadBooksInSeries(series_id, count)
    if not self.plugin.api or not series_id then return {} end
    local books = self.plugin.api:get_all_series_books(series_id) or {}
    local out = {}
    for _i, b in ipairs(books) do
        local rp = b.readProgress
        if not (type(rp) == "table" and rp.completed) then
            table.insert(out, b)
            if #out >= count then break end
        end
    end
    return out
end

--- The first chapter of a series (in reading order) that is not finished,
-- or nil when everything is read. The server's read count is used to start
-- near the right page; chapters read out of order are caught by a full scan.
function Sync:getNextUnreadBook(series)
    if not self.plugin.api or not series or not series.id then return nil end
    local unread = tonumber(series.booksUnreadCount) or (series.yomi and tonumber(series.yomi.unread))
    if unread == 0 then return nil end
    local size = 100
    local start = math.floor((tonumber(series.booksReadCount) or 0) / size)
    local function scan(from, to)
        for page = from, to do
            local res = self.plugin.api:get_series_books(series.id, page, size)
            if type(res) ~= "table" then return nil, true end
            local content = res.content or res
            for _i, b in ipairs(content) do
                local rp = b.readProgress
                if not (type(rp) == "table" and rp.completed) and not Whole.skips(self.plugin.settings, b) then return b end
            end
            if res.last == true or #content < size then return nil end
        end
        return nil
    end
    local found, failed = scan(start, start + 500)
    if found or failed or start == 0 then return found end
    return (scan(0, start - 1))
end

function Sync:getBookAndFollowing(book, count)
    local list = { book }
    if not self.plugin.api or not book or not book.id then return list end
    local current = book.id
    for _ = 1, count do
        local nxt = self.plugin.api:get_next_book(current)
        if type(nxt) ~= "table" or not nxt.id then break end
        table.insert(list, nxt)
        current = nxt.id
    end
    return list
end

function Sync:getManagedDownloadsSize()
    local lfs = require("libs/libkoreader-lfs")
    local total, count = 0, 0
    for path in pairs(self.plugin.settings.downloaded_books or {}) do
        local attr = lfs.attributes(path)
        if attr and attr.mode == "file" then
            total = total + attr.size
            count = count + 1
        end
    end
    return total, count
end

function Sync:purgeSidecar(filepath)
    pcall(function()
        local DocSettings = require("docsettings")
        local has = true
        if DocSettings.hasSidecarFile then has = DocSettings:hasSidecarFile(filepath) end
        if has then DocSettings:open(filepath):purge() end
    end)
end

function Sync:enforceDownloadCap(protect_path, quiet)
    local max_gb = tonumber(self.plugin.settings.max_download_gb)
    if not max_gb or max_gb <= 0 then return end
    local max_bytes = math.floor(max_gb * 1024 * 1024 * 1024)
    local lfs = require("libs/libkoreader-lfs")
    local reg = self.plugin.settings.downloaded_books or {}
    local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
    local entries, total, changed = {}, 0, false
    for path, ts in pairs(reg) do
        local attr = lfs.attributes(path)
        if attr and attr.mode == "file" then
            total = total + attr.size
            table.insert(entries, { path = path, ts = tonumber(ts) or attr.modification or 0, size = attr.size })
        else
            reg[path] = nil
            changed = true
        end
    end
    if total > max_bytes then
        table.sort(entries, function(a, b) return a.ts < b.ts end)
        local evicted = 0
        for _i, e in ipairs(entries) do
            if total <= max_bytes then break end
            if e.path ~= protect_path and e.path ~= open_path then
                os.remove(e.path)
                self:purgeSidecar(e.path)
                reg[e.path] = nil
                self.plugin.settings.matched_books_cache[e.path] = nil
                total = total - e.size
                evicted = evicted + 1
                changed = true
            end
        end
        if evicted > 0 then
            if quiet then
                logger.info("kouchiyomi: storage cap removed", evicted, "old chapter(s)")
            else
                local _ = self.plugin.i18n._
                local T = self.plugin.i18n.T
                self.plugin:notify(T(_("Storage cap: removed %1 old chapter(s)"), evicted), "info")
            end
        end
    end
    if changed then self.plugin:saveSettings() end
end

--- Download one chapter; calls on_success(path) / on_failure(err) on the next tick.
function Sync:downloadBook(book, series_title, on_success, on_failure, series)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    series = series or book.__series
    if not series and self.plugin.api and book.seriesId then
        local s = self.plugin.api:get_series_quiet(book.seriesId)
        if type(s) == "table" then series = s; book.__series = s end
    end
    series_title = series_title or book.seriesTitle or (series and (series.name or (series.metadata and series.metadata.title)))
    if not self.plugin.api then
        if on_failure then on_failure("Not configured") end
        return
    end
    local local_path, filename = self:getBookLocalPath(book, series_title)
    if not local_path then
        if on_failure then on_failure("No download directory") end
        return
    end
    local util = require("util")
    local final_dir = local_path:match("(.*)/[^/]+")
    util.makePath(final_dir .. "/")

    local InfoMessage = require("ui/widget/infomessage")
    local msg = InfoMessage:new{ text = T(_("Downloading %1..."), filename) }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local tmp_path = local_path .. ".part"

    UIManager:nextTick(function()
        local ok, err = self.plugin.api:download_book(book.id, tmp_path, function(done, total)
            if total and total > 0 and done % 5 == 0 then
                UIManager:close(msg)
                msg = InfoMessage:new{ text = T(_("Downloading %1... page %2/%3"), filename, done, total) }
                UIManager:show(msg)
                UIManager:forceRePaint()
            end
        end, { no_join = book.__no_join })
        UIManager:close(msg)
        if ok then
            if self:_finishDownload(book, series_title, series, local_path, tmp_path, false) == false then
                if on_failure then UIManager:nextTick(function() on_failure("could not save the file") end) end
                return
            end
            if on_success then UIManager:nextTick(function() on_success(local_path) end) end
        else
            os.remove(tmp_path)
            logger.warn("kouchiyomi: download failed", tostring(err))
            self.plugin:notify(T(_("Download failed: %1"), tostring(err)), "error")
            if on_failure then UIManager:nextTick(function() on_failure(tostring(err)) end) end
        end
    end)
end

--- Everything that happens once the archive is on disk: bind it to the
-- book, seed progress and bookmarks, fetch the cover, apply the storage
-- cap. Shared by foreground and background downloads.
function Sync:_finishDownload(book, series_title, series, local_path, tmp_path, quiet)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local final_dir = local_path:match("(.*)/[^/]+")
    if not series and self.plugin.api and book.seriesId then
        local s = self.plugin.api:get_series_quiet(book.seriesId)
        if type(s) == "table" then series = s end
    end
    -- The file first: recorded as downloaded before it was in place, a failed rename (FAT, a full card) left a
    -- chapter the plugin believed it had and KOReader could not open.
    local renamed, rename_err = os.rename(tmp_path, local_path)
    if not renamed then
        logger.warn("kouchiyomi: could not move the download into place:", tostring(rename_err), local_path)
        pcall(os.remove, tmp_path)
        if not quiet then self.plugin:notify(T(_("Download failed: %1"), tostring(rename_err)), "error") end
        return false
    end
    self.plugin.settings.matched_books_cache[local_path] = book.id
    self.plugin.settings.downloaded_books = self.plugin.settings.downloaded_books or {}
    self.plugin.settings.downloaded_books[local_path] = os.time()
    self.plugin:saveSettings()
    pcall(Sidecar.saveBookMetadata, local_path, book, series_title, series)
    -- the rename and the sidecar folder are directory entries of their own; see Zip.sync_file
    require("uchi/zip").sync_dir(local_path)
    pcall(function() require("uchi/zip").sync_dir(local_path:gsub("%.[^./]+$", "") .. ".sdr/x") end)
    -- Seed the sidecar with the server's progress and bookmarks so the
    -- chapter opens where you left it on another device.
    pcall(function()
        local rp = book.readProgress
        local total = book.media and book.media.pagesCount
        if type(rp) == "table" and ((rp.page or 0) > 0 or rp.completed) then
            Sidecar.writeLocalProgress(local_path, rp.page, total, rp.completed)
        end
        if self.plugin.bookmarks and self.plugin.settings.sync_bookmarks then
            -- A new file: whatever was agreed with the old one (deleted after reading) no longer describes it.
            self.plugin.bookmarks:forgetChapter(book.id)
            local all, complete = self.plugin.bookmarks:fetchServerBookmarks(book.seriesId)
            if all then self.plugin.bookmarks:syncClosedDocument(local_path, book.id, all[book.id] or {}, complete) end
        end
    end)
    self:downloadSeriesCoverIfMissing(book, final_dir, series_title)
    pcall(function() self.plugin.cache:cacheThumbnail("book", book.id, book.artVersion) end)
    self:enforceDownloadCap(local_path, quiet)
    local label = Labels.display(book, true, series_title)
    if quiet then
        -- Read-ahead is invisible by design: nothing on screen while reading.
        logger.info("kouchiyomi: read-ahead finished:", label, local_path)
    else
        self.plugin:notify(T(_("Saved: %1"), label), "info")
    end
    UIManager:nextTick(function()
        pcall(function()
            local BookInfoManager = require("plugins/coverbrowser.koplugin/bookinfomanager")
            if BookInfoManager and BookInfoManager.deleteBookInfo then BookInfoManager:deleteBookInfo(local_path) end
        end)
        local okfm, FileManager = pcall(require, "apps/filemanager/filemanager")
        if okfm and FileManager.instance then FileManager.instance:onRefresh() end
    end)
end

-- ---------------------------------------------------------------------------
-- Background downloads (read-ahead)
-- ---------------------------------------------------------------------------

function Sync:isDownloading(book_id)
    return book_id ~= nil and Sync.jobs[tostring(book_id)] ~= nil
end

function Sync:backgroundJobCount()
    local n = 0
    for _ in pairs(Sync.jobs) do n = n + 1 end
    return n
end

--- Fetch a chapter in a forked subprocess so the reader stays responsive.
-- The parent polls for completion and then finalises the file exactly like
-- a foreground download. Returns true when a job is running for the book.
function Sync:startBackgroundDownload(book, series_title, series)
    if not self.plugin.api or type(book) ~= "table" or not book.id then return false end
    local key = tostring(book.id)
    if Sync.jobs[key] then return true end
    series_title = series_title or book.seriesTitle or (series and ((series.metadata and series.metadata.title) or series.name))
    local local_path = self:getBookLocalPath(book, series_title)
    if not local_path then return false end
    local lfs = require("libs/libkoreader-lfs")
    if Sync.usableChapter(local_path) then return false end
    require("util").makePath(local_path:match("(.*)/[^/]+") .. "/")
    local tmp_path, err_path = local_path .. ".part", local_path .. ".err"
    os.remove(tmp_path)
    os.remove(err_path)
    local api = self.plugin.api
    local pid = FFIUtil.runInSubProcess(function()
        local ok, err = api:download_book(book.id, tmp_path)
        if not ok then
            os.remove(tmp_path)
            local f = io.open(err_path, "w")
            if f then f:write(tostring(err)); f:close() end
        end
    end)
    if not pid then
        logger.warn("kouchiyomi: could not start a background download (fork failed)")
        return false
    end
    UIManager:preventStandby()
    Sync.jobs[key] = {
        pid = pid, book = book, series_title = series_title, series = series,
        local_path = local_path, tmp_path = tmp_path, err_path = err_path, started = os.time(),
    }
    logger.info("kouchiyomi: background download started:", key, local_path)
    if not Sync.poller then
        Sync.poller = true
        UIManager:scheduleIn(3, Sync._pollJobs)
    end
    return true
end

function Sync._pollJobs()
    Sync.poller = nil
    local lfs = require("libs/libkoreader-lfs")
    local live = Sync.live
    for key, job in pairs(Sync.jobs) do
        if not job.killed and os.time() - job.started > 15 * 60 then
            job.killed = true
            pcall(FFIUtil.terminateSubProcess, job.pid)
        end
        if FFIUtil.isSubProcessDone(job.pid) then
            Sync.jobs[key] = nil
            UIManager:allowStandby()
            local attr = lfs.attributes(job.tmp_path)
            local errf = io.open(job.err_path, "r")
            local err = errf and errf:read("*a") or nil
            if errf then errf:close() end
            os.remove(job.err_path)
            local live_sync = live and (live.sync or Sync:new(live))
            if attr and attr.size > 0 and not err and not job.killed and live_sync then
                local ok, e = pcall(live_sync._finishDownload, live_sync, job.book, job.series_title, job.series, job.local_path, job.tmp_path, true)
                if not ok then
                    logger.warn("kouchiyomi: finishing background download failed:", tostring(e))
                    os.remove(job.tmp_path)
                end
            else
                os.remove(job.tmp_path)
                logger.warn("kouchiyomi: background download failed:", key, tostring(err or (job.killed and "timed out") or "no file"))
            end
        end
    end
    if next(Sync.jobs) then
        Sync.poller = true
        UIManager:scheduleIn(3, Sync._pollJobs)
    end
end

--- Remember the next chapter and fetch the next `depth` chapters that are
-- not on the device yet, in the background.
function Sync:readAhead(book_id, depth)
    depth = tonumber(depth) or 0
    if not self.plugin.api or not book_id then return end
    -- Streaming means "do not put chapters on this device", and reading ahead
    -- did it anyway: the next chapters were downloaded whatever the open mode
    -- said. Remembering the next chapter is still worth doing offline, so only
    -- the fetching stops.
    -- The chapters ahead are the open one's series, so a series in an 18+ library fetches nothing (answered from what
    -- is known: this runs on the open path and must not wait on the server).
    local doc = self.plugin.ui and self.plugin.ui.document
    local sid = doc and doc.file and self:getSeriesIdForDoc(doc.file)
    local mode = self.plugin:openModeFor({ seriesId = sid }, nil, true)
    local fetch = mode ~= "stream"
    local cur = book_id
    for i = 1, math.max(1, depth) do
        local nb = self.plugin.api:get_next_book(cur)
        if type(nb) ~= "table" or not nb.id then break end
        if i == 1 then self:cacheNextChapter(book_id, nb) end
        if fetch and depth >= i and not self:isBookDownloaded(nb) and not self:isDownloading(nb.id) then
            self:startBackgroundDownload(nb, nb.seriesTitle, nil)
        end
        cur = nb.id
    end
end

--- Wait for a background download of `book` to land, then open it.
function Sync:openWhenReady(book, local_path, open_fn)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local lfs = require("libs/libkoreader-lfs")
    local InfoMessage = require("ui/widget/infomessage")
    -- One wait per chapter, and dismissing the message is "never mind": a second wait for the same chapter (the
    -- next-chapter button pressed again) used to start a second poller, and a dismissed one still opened the
    -- chapter minutes later over whatever was on screen.
    local key = tostring(book.id)
    Sync.waiting = Sync.waiting or {}
    if Sync.waiting[key] then return end
    local waiter = { cancelled = false }
    Sync.waiting[key] = waiter
    local msg
    msg = InfoMessage:new{
        text = T(_("Waiting for %1 to finish downloading... (tap to stop waiting)"), Labels.chapter(book)),
        dismiss_callback = function() waiter.cancelled = true end,
    }
    UIManager:show(msg)
    local tries = 0
    local function done()
        if Sync.waiting[key] == waiter then Sync.waiting[key] = nil end
    end
    local function poll()
        if waiter.cancelled then return done() end
        tries = tries + 1
        if Sync.usableChapter(local_path) then
            done()
            waiter.cancelled = true
            UIManager:close(msg)
            open_fn(local_path)
            return
        end
        if not self:isDownloading(book.id) or tries > 400 then
            done()
            waiter.cancelled = true
            UIManager:close(msg)
            self.plugin:notify(T(_("%1 did not finish downloading."), Labels.chapter(book)), "error")
            return
        end
        UIManager:scheduleIn(2, poll)
    end
    UIManager:scheduleIn(1, poll)
end

-- ---------------------------------------------------------------------------
-- Cleanup of finished chapters
-- ---------------------------------------------------------------------------

--- Remove a downloaded chapter and everything the plugin knows about it.
--- `purge_history` also takes the chapter out of KOReader's own history, which
-- is its own list of titles and outlives the file. Only wanted where the point
-- is that no trace is left (18+); an ordinary cleanup leaves history alone.
--- Does this CBZ have AVIF pages? The names are all in the zip's central directory, at the end of the file.
function Sync.holdsAvifPages(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 65536))
    local tail = f:read("*a") or ""
    f:close()
    return tail:lower():find(".avif", 1, true) ~= nil
end

--- Once ever: remove the chapters earlier versions downloaded with AVIF pages. KOReader cannot open them, and a chapter
-- already on the device is opened rather than fetched, so each would go on failing. Tapping one now downloads it readable.
function Sync:sweepAvifDownloads()
    if self.plugin.settings.avif_sweep_done then return end
    self.plugin.settings.avif_sweep_done = true
    for _i, info in ipairs(self:getDownloadedBookInfos()) do
        if Sync.holdsAvifPages(info.path) then
            logger.info("kouchiyomi: removing a chapter KOReader cannot open:", info.path)
            self:deleteDownloadedFile(info.path, false)
        end
    end
    self.plugin:saveSettings()
end

function Sync:deleteDownloadedFile(path, purge_history)
    os.remove(path)
    self:purgeSidecar(path)
    if purge_history then
        pcall(function() require("readhistory"):removeItemByPath(path) end)
    end
    self.plugin.settings.matched_books_cache[path] = nil
    if self.plugin.settings.downloaded_books then self.plugin.settings.downloaded_books[path] = nil end
    UIManager:nextTick(function()
        pcall(function()
            local BookInfoManager = require("plugins/coverbrowser.koplugin/bookinfomanager")
            if BookInfoManager and BookInfoManager.deleteBookInfo then BookInfoManager:deleteBookInfo(path) end
        end)
        local okfm, FileManager = pcall(require, "apps/filemanager/filemanager")
        if okfm and FileManager.instance then FileManager.instance:onRefresh() end
    end)
end

--- How long a finished chapter stays on the device before its file goes.
-- 0 = as soon as Uchiyomi confirms it read, which is what this did
-- unconditionally until 0.7.0.
function Sync:cleanupDelay()
    local days = tonumber(self.plugin.settings.keep_read_chapters_days) or 0
    if days <= 0 then return 0 end
    return math.floor(days * 86400)
end

--- The folder a downloaded chapter sits in which, with download_to_subfolder
-- on (the default), is its series.
local function folder_of(path)
    return tostring(path or ""):match("^(.*)/[^/]+$") or ""
end

--- When one pending-cleanup entry was finished. Entries are { id, ts }; a
-- bare number is accepted so the rule can be read against any timestamped set.
local function ts_of(entry)
    if type(entry) == "table" then return tonumber(entry.ts) end
    return tonumber(entry)
end

--[[
    Is this one of the `count` most recently finished chapters of its series --
    the ones just behind where the reader is, and so the ones a turn-back or a
    catch-up jump is most likely to want?

    Ranked among the chapters awaiting cleanup, which is exactly the set of
    chapters that have been read and are still on the device. Chapters waiting
    ahead of the reader (read-ahead downloads) are not in it and so cannot eat
    the budget, which is the whole point of counting the read ones.

    Finish order, not chapter number: it needs no metadata and no filesystem,
    and reading a series forwards makes the two the same order anyway. Per
    folder, which with download_to_subfolder on (the default) is per series, so
    one series cannot spend another's budget.

    The invariant this gives: once a series has more than `count` read chapters
    on the device, finishing another one releases the oldest. A series left
    part-way keeps its last `count` chapters until the storage cap or a manual
    delete takes them.
--]]
function Sync.isAmongNewest(path, entries, count)
    count = tonumber(count) or 0
    if count <= 0 or type(entries) ~= "table" then return false end
    local mine = ts_of(entries[path])
    if mine == nil then return false end
    local dir = folder_of(path)
    local newer = 0
    for other, entry in pairs(entries) do
        if other ~= path and folder_of(other) == dir then
            local ts = ts_of(entry) or 0
            -- Ties broken by path, so the kept set is stable and exactly
            -- `count` big even when a batch is finished in the same second.
            if ts > mine or (ts == mine and other > path) then
                newer = newer + 1
                if newer >= count then return false end
            end
        end
    end
    return true
end

--[[
    What to do with one entry of the pending-cleanup list -- the whole retention
    rule in one place, and the part of the cleanup worth a test
    (tests/cleanup.lua).

    Two reasons to keep a finished chapter, and either one is enough: it is
    still inside its grace period, or it is one of the newest few in its series.
    The first bounds how long a chapter survives, the second bounds how many.

    `among_newest` may be a boolean or a function returning one. Working it out
    means walking the pending list, so it is asked for last -- with a grace
    period set, most entries never get that far.

    Returns:
      "touch"  the chapter is open again: restart its grace period
      "forget" the file is gone already; stop tracking it
      "wait"   a reason to keep it still stands; do not even ask the server
      "ask"    nothing holds it now: the server decides read -> gone
--]]
function Sync.cleanupVerdict(age, delay, exists, is_open, among_newest)
    if is_open then return "touch" end
    if not exists then return "forget" end
    if (tonumber(age) or 0) < (tonumber(delay) or 0) then return "wait" end
    if type(among_newest) == "function" then among_newest = among_newest() end
    if among_newest then return "wait" end
    return "ask"
end

--- Called when the reader moves on from a finished chapter: the file may go
-- once Uchiyomi confirms the chapter is read and its grace period is up
-- (processCleanup). Finishing a chapter again restarts that period.
function Sync:scheduleCleanup(path, book_id, confirmed)
    if not path or not book_id then return end
    if self.plugin.settings.delete_read_on_advance == false then return end
    local pend = self.plugin.settings.pending_cleanup or {}
    -- `confirmed`: Uchiyomi took the completion as this chapter ended, so when its time comes there is nothing to ask.
    pend[path] = { id = tostring(book_id), ts = os.time(), confirmed = confirmed and true or nil }
    self.plugin.settings.pending_cleanup = pend
    self.plugin:saveSettings()
end

--- Delete scheduled files that are out of their grace period and that
-- Uchiyomi has as read. Needs the server; anything it cannot confirm now is
-- tried again later.
function Sync:processCleanup()
    local pend = self.plugin.settings.pending_cleanup
    if not pend or not next(pend) or not self.plugin.api then return end
    if self.plugin.settings.delete_read_on_advance == false then
        self.plugin.settings.pending_cleanup = {}
        self.plugin:saveSettings()
        return
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then return end
    local lfs = require("libs/libkoreader-lfs")
    local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
    local delay = self:cleanupDelay()
    local keep_newest = tonumber(self.plugin.settings.keep_newest_chapters) or 0
    local now = os.time()
    local removed, changed = {}, false
    -- At most a few questions per pass: a binge of 40 chapters comes due together a week later, and asking about
    -- each in one go was ~40 sequential requests on waking (2026-12-11 server log). The rest wait for the next pass.
    local asks = 0
    for path, entry in pairs(pend) do
        -- Entries written before grace periods existed carried the id alone.
        -- They start their period now rather than being swept on the upgrade.
        if type(entry) ~= "table" then
            entry = { id = tostring(entry), ts = now }
            pend[path] = entry
            changed = true
        end
        local verdict = Sync.cleanupVerdict(now - (tonumber(entry.ts) or now), delay,
            lfs.attributes(path, "mode") == "file", path == open_path,
            function() return Sync.isAmongNewest(path, pend, keep_newest) end)
        if verdict == "touch" then
            entry.ts = now
            changed = true
        elseif verdict == "forget" then
            pend[path] = nil; changed = true
        elseif verdict == "ask" and entry.confirmed then
            self:deleteDownloadedFile(path)
            table.insert(removed, path:match("([^/]+)$") or path)
            pend[path] = nil; changed = true
        elseif verdict == "ask" and asks < 5 then
            asks = asks + 1
            local book, _err, code = self.plugin.api:get_book(entry.id)
            if type(book) == "table" then
                local rp = book.readProgress
                if type(rp) == "table" and rp.completed then
                    self:deleteDownloadedFile(path)
                    table.insert(removed, Labels.display(book, true))
                end
                -- either way it is settled: read -> gone, not read -> kept
                pend[path] = nil; changed = true
            elseif code == 404 then
                pend[path] = nil; changed = true
            end
        end
    end
    if changed then self.plugin:saveSettings() end
    if #removed > 0 then
        -- Silent on purpose: this runs as a chapter opens. Diagnostics and the log record it.
        logger.info("kouchiyomi: removed read chapter(s):", table.concat(removed, ", "))
    end
end

--- Download a run of chapters one after another. `skipped` counts the 18+ ones
-- passed over: they are skipped rather than streamed, because streaming a batch
-- would mean N viewers opening in a row, and nobody asked to read them now.
function Sync:downloadBooksSeq(books, index, on_done, skipped)
    index = index or 1
    skipped = skipped or 0
    if index > #books then
        if on_done then on_done(skipped) end
        return
    end
    local book = books[index]
    if books[index + 1] then self:cacheNextChapter(book.id, books[index + 1]) end
    local step = function() self:downloadBooksSeq(books, index + 1, on_done, skipped) end
    self:downloadBook(book, book.seriesTitle, step, step)
end

function Sync:downloadSeriesCoverIfMissing(book, final_dir, series_title)
    if not self.plugin.api then return end
    if not (self.plugin.settings.download_to_subfolder and series_title and series_title ~= "") then return end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(final_dir, "mode") ~= "directory" then return end
    for file in lfs.dir(final_dir) do
        if file:match("^%.cover%.") or file == ".cover" then return end
    end
    if not book.seriesId then return end
    local img = self.plugin.api:download_series_thumbnail(book.seriesId)
    if type(img) ~= "string" or #img == 0 then return end
    local ext = "jpg"
    if img:sub(1, 4) == "\137PNG" then ext = "png"
    elseif img:sub(1, 4) == "RIFF" and img:sub(9, 12) == "WEBP" then ext = "webp"
    elseif img:sub(1, 3) == "GIF" then ext = "gif" end
    local f = io.open(final_dir .. "/.cover." .. ext, "wb")
    if f then f:write(img); f:close() end
end

-- ---------------------------------------------------------------------------
-- Next chapter
-- ---------------------------------------------------------------------------

local function next_descriptor(book)
    if type(book) ~= "table" or not book.id then return nil end
    return {
        id = book.id, name = book.name, seriesId = book.seriesId, seriesTitle = book.seriesTitle,
        media = book.media and { pagesCount = book.media.pagesCount } or nil,
        metadata = book.metadata and { title = book.metadata.title, number = book.metadata.number, numberSort = book.metadata.numberSort } or nil,
    }
end

--- Ask the server which chapter follows book_id and remember it, so the
-- answer is known later when Wi-Fi is gone. Returns the book, or nil, err, code.
function Sync:cacheNextChapterFor(book_id)
    if not self.plugin.api or not book_id then return nil end
    local nb, err, code = self.plugin.api:get_next_book(book_id)
    if nb then self:cacheNextChapter(book_id, nb) end
    return nb, err, code
end

function Sync:cacheNextChapter(book_id, next_book)
    local desc = next_descriptor(next_book)
    if not book_id or not desc then return end
    local cache = self.plugin.settings.next_chapter_cache or {}
    cache[tostring(book_id)] = desc
    self.plugin.settings.next_chapter_cache = cache
    self.plugin:saveSettings()
end

--- Called from the end-of-book hook when the reader turns past the last
-- page of a linked chapter. Marks the chapter finished in KOReader, records
-- it as read on Uchiyomi (buffered when that is not possible right now) and
-- shows the chapter-end dialog for the next chapter of the series. Returns
-- true when the dialog was shown, else false plus the reason.
function Sync:promptNextChapter(ui, show_native)
    if not ui or not ui.document then return false, "no document" end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    if not book_id then return false, "not linked" end
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local NetworkMgr = require("ui/network/manager")
    local lfs = require("libs/libkoreader-lfs")

    -- 1. Finished: mark it so in KOReader (book status "finished") ...
    self:markOpenDocComplete(ui)
    -- 2. ... and on Uchiyomi. A failed push is buffered like an offline one so
    --    it is retried on the next flush instead of being lost.
    local total = page_count(ui)
    self.plugin.last_pushed_page = total
    local online = NetworkMgr:isOnline() and self.plugin.api ~= nil
    local pushed = false
    if online then
        local ok, err = self.plugin.api:put_progress(book_id, total, true, false)
        if ok then pushed = true else logger.warn("kouchiyomi: completion push failed:", tostring(err)) end
    end
    -- Said: closing this chapter on its way to the next has nothing left to push.
    if pushed then Sync.setBaseline(self.plugin, current_page(ui)) end
    if not pushed then self:bufferOfflineProgress(book_id, total, total, true) end

    local info = self:getOfflineBookInfo(filepath)
    local current = {
        id = book_id, seriesId = info.series_id, seriesTitle = info.series, name = info.title,
        metadata = { title = info.title, number = info.series_index and tostring(info.series_index) or nil },
    }

    local dialog
    local function close() if dialog then UIManager:close(dialog) end end
    -- Moving on: the finished file may go once Uchiyomi has it as read.
    local function leave_for(path)
        self:scheduleCleanup(filepath, book_id, pushed)
        Sync.openAt(ui, path)
    end
    local default_row = {
        { text = _("Default action"), callback = function() close(); if show_native then show_native() end end },
        { text = _("Cancel"), callback = function() close() end },
    }

    -- 3. Which chapter is next, and where it is.
    local next_book, state, note, local_path
    -- Read-ahead asked the server which chapter follows a few seconds after this one opened: that answer is used,
    -- not asked again, so the next chapter is a request closer.
    local known = (self.plugin.settings.next_chapter_cache or {})[tostring(book_id)]
    if type(known) == "table" and known.id then
        next_book = known
    elseif online then
        local nb, err, code = self:cacheNextChapterFor(book_id)
        if nb then
            next_book = nb
        elseif code == 404 then
            state = "last"
        elseif code == nil then
            -- No answer is not "no next chapter": the cached answer below still knows which one it is.
            note = _("Could not reach Uchiyomi.")
        else
            note = T(_("Uchiyomi did not answer (%1)."), tostring(err))
        end
    else
        note = _("Offline.")
    end
    if not next_book and state ~= "last" then
        -- Only the chapter Uchiyomi itself named as next (cached while
        -- online) is ever considered: guessing from files on the device
        -- would skip chapters.
        local cached = self.plugin.settings.next_chapter_cache and self.plugin.settings.next_chapter_cache[tostring(book_id)]
        if cached then next_book = cached else state = "unknown" end
    end
    if next_book then
        local_path = self:getBookLocalPath(next_book, next_book.seriesTitle)
        if local_path and Sync.usableChapter(local_path, true) then
            state = "ready"
        elseif self:isDownloading(next_book.id) then
            state = "downloading"
        else
            state = "missing"
        end
        if online then pcall(function() self.plugin.cache:cacheThumbnail("book", next_book.id, next_book.artVersion) end) end
    end

    -- Runs once the server is reachable again: record the finished chapter,
    -- ask which chapter is next, download it if needed and open it.
    local function fetch_and_open_next()
        if not self.plugin.api then
            self.plugin:notify(_("Uchiyomi is not configured."), "error")
            return
        end
        self:flushOfflineProgress(false)
        local nb, err2, code2 = self:cacheNextChapterFor(book_id)
        if not nb then
            if code2 == 404 then
                self.plugin:notify(_("This was the last chapter on the server."), "info")
                return
            end
            local cached = self.plugin.settings.next_chapter_cache and self.plugin.settings.next_chapter_cache[tostring(book_id)]
            if not cached then
                self.plugin:notify(T(_("Could not fetch the next chapter: %1"), tostring(err2)), "error")
                return
            end
            nb = cached
        end
        local p = self:getBookLocalPath(nb, nb.seriesTitle)
        if p and Sync.usableChapter(p, true) then
            leave_for(p)
        elseif self:isDownloading(nb.id) then
            self:openWhenReady(nb, p, leave_for)
        else
            self:downloadBook(nb, nb.seriesTitle, leave_for)
        end
    end

    local mode = self.plugin:openModeFor(next_book or current)

    -- A shuffle read at the end of its series goes on to another one.
    if state == "last" and online then
        local series_id = current.seriesId or self:getSeriesIdForDoc(filepath)
        if Shuffle.atSeriesEnd(self.plugin, series_id, { open_file = leave_for }) then return true end
    end

    -- 4. Auto-advance: no dialog when the way forward is clear. The dialog
    --    is kept for the cases that need a decision (offline and missing,
    --    unknown, last chapter, server error).
    -- A gap in the numbering is said, never driven through: the dialog names it.
    local gap = next_book and require("uchi/gap").between(current, next_book)
    if self.plugin.settings.auto_advance ~= false and next_book and not gap then
        if state == "ready" then
            leave_for(local_path)
            return true
        elseif state == "downloading" then
            self:openWhenReady(next_book, local_path, leave_for)
            return true
        elseif state == "missing" and online then
            if mode == "stream" then
                self.plugin.stream:open(next_book)
            else
                self:downloadBook(next_book, next_book.seriesTitle, leave_for)
            end
            return true
        end
    end

    local buttons = {}
    if state == "ready" then
        table.insert(buttons, { { text = _("Open next chapter"), is_enter_default = true,
            callback = function() close(); leave_for(local_path) end } })
    elseif state == "downloading" then
        table.insert(buttons, { { text = _("Open when ready"), is_enter_default = true,
            callback = function() close(); self:openWhenReady(next_book, local_path, leave_for) end } })
        if online and (mode ~= "download" or self.plugin.settings.offer_stream) then
            table.insert(buttons, { { text = _("Stream it instead"),
                callback = function() close(); self.plugin.stream:open(next_book) end } })
        end
    elseif state == "missing" and online then
        if mode ~= "stream" then
            table.insert(buttons, { { text = _("Download & open"), is_enter_default = mode == "download",
                callback = function() close(); self:downloadBook(next_book, next_book.seriesTitle, leave_for) end } })
        end
        if mode ~= "download" or self.plugin.settings.offer_stream then
            table.insert(buttons, { { text = _("Stream next chapter"), is_enter_default = mode == "stream",
                callback = function() close(); self.plugin.stream:open(next_book) end } })
        end
    elseif state == "missing" or state == "unknown" then
        table.insert(buttons, { { text = online and _("Try again") or _("Turn on Wi-Fi and fetch it"), is_enter_default = true,
            callback = function() close(); NetworkMgr:runWhenOnline(fetch_and_open_next) end } })
    end
    table.insert(buttons, default_row)

    dialog = ChapterEnd.show{
        plugin = self.plugin, current = current, series_title = info.series,
        next_book = next_book, state = state, note = note, buttons = buttons,
    }
    return true
end

-- ---------------------------------------------------------------------------
-- Previous chapter
-- ---------------------------------------------------------------------------

function Sync:cachePreviousChapter(book_id, prev_book)
    local desc = next_descriptor(prev_book)
    if not book_id or not desc then return end
    local cache = self.plugin.settings.prev_chapter_cache or {}
    cache[tostring(book_id)] = desc
    self.plugin.settings.prev_chapter_cache = cache
    self.plugin:saveSettings()
end

--- What we already know about the chapter before book_id, without asking the
-- server: either a remembered answer, or the other side of the read-ahead's
-- "the chapter after X is this one", which gives an id we can look for on the
-- device. Returns a book-like table, or an id, or nil.
function Sync:knownPreviousChapter(book_id)
    local s = self.plugin.settings
    local cached = (s.prev_chapter_cache or {})[tostring(book_id)]
    if cached then return cached end
    for id, desc in pairs(s.next_chapter_cache or {}) do
        if type(desc) == "table" and tostring(desc.id) == tostring(book_id) then
            return nil, id
        end
    end
    return nil
end

--[[
    Turning back past the first page of a linked chapter: open the previous
    chapter of the series at its last page.

    Deliberately not the mirror image of promptNextChapter: going back is not
    finishing anything, so nothing is marked read, nothing is queued for
    deletion and the server is only asked which chapter comes before this one.

    Returns true when we took it from here, false plus a reason otherwise (the
    caller then lets the turn do whatever it would have done, which is nothing).
--]]
function Sync:openPreviousChapter(ui)
    if not ui or not ui.document then return false, "no document" end
    local filepath = ui.document.file
    local book_id = filepath and self:getOrMatchBook(filepath)
    if not book_id then return false, "not linked" end
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    local NetworkMgr = require("ui/network/manager")
    local lfs = require("libs/libkoreader-lfs")
    local InfoMessage = require("ui/widget/infomessage")
    local online = NetworkMgr:isOnline() and self.plugin.api ~= nil

    -- 1. Which chapter is before this one. What we already know first: the
    --    answer is the same offline, and it saves a round trip mid-read.
    local prev, prev_id = self:knownPreviousChapter(book_id)
    local local_path = prev and self:getBookLocalPath(prev, prev.seriesTitle)
    if not prev and prev_id then
        -- Only an id (learned from the read-ahead's next-chapter cache): enough
        -- when that chapter is still on the device, which is the usual case for
        -- one just read.
        local p = self:getLocalPathForBookId(prev_id)
        if p then
            -- On the class, not the instance: the plugin is re-created with the new
            -- document, so an instance field would not survive the open.
            Sync.openAt(ui, p, "last")
            return true
        end
    end
    if not prev and online then
        local msg = InfoMessage:new{ text = _("Looking for the previous chapter...") }
        UIManager:show(msg)
        UIManager:forceRePaint()
        local found, err = self.plugin.api:get_previous_book(book_id)
        UIManager:close(msg)
        if found then
            prev = found
            self:cachePreviousChapter(book_id, found)
            local_path = self:getBookLocalPath(prev, prev.seriesTitle)
            pcall(function() self.plugin.cache:cacheThumbnail("book", prev.id, prev.artVersion) end)
        elseif err then
            self.plugin:notify(T(_("Could not fetch the previous chapter: %1"), tostring(err)), "error")
            return true
        else
            self.plugin:notify(_("This is the first chapter of the series."), "info")
            return true
        end
    end
    if not prev then
        self.plugin:notify(_("The previous chapter is not on this device, and Uchiyomi cannot be reached."), "info")
        return true
    end

    -- 2. Open it at its last page.
    local function open_at_end(path)
        -- On the class, not the instance: the plugin is re-created with the new
        -- document, so an instance field would not survive the open.
        Sync.openAt(ui, path, "last")
    end
    if local_path and Sync.usableChapter(local_path, true) then
        open_at_end(local_path)
        return true
    end
    if self:isDownloading(prev.id) then
        self:openWhenReady(prev, local_path, open_at_end)
        return true
    end
    if not online then
        self.plugin:notify(T(_("%1 is not on this device."), Labels.chapter(prev)), "info")
        return true
    end
    if self.plugin:openModeFor(prev) == "stream" then
        -- The streamed chapter starts at its last page too; Stream:open clamps.
        self.plugin.stream:open(prev, (prev.media and tonumber(prev.media.pagesCount)) or 99999)
    else
        self:downloadBook(prev, prev.seriesTitle, open_at_end)
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Leaving no trace of 18+ chapters
-- ---------------------------------------------------------------------------

--- The series folder a chapter sat in, once it is empty: an 18+ series' NAME is
-- as much of a leak as its chapters, and the folder keeps the cover the plugin
-- cached beside them.
function Sync:removeEmptySeriesFolder(dir)
    if not dir or dir == "" then return false end
    local download_dir = self.plugin:getDownloadDir()
    -- Never the download root itself, and nothing outside it.
    if not download_dir or dir == download_dir or not dir:find(download_dir, 1, true) then return false end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dir, "mode") ~= "directory" then return false end
    -- The cover the plugin cached beside the chapters is the only thing it may
    -- clear up itself. Anything else still in there -- a chapter, a leftover
    -- sidecar folder, something the reader put there -- and the folder stays.
    local covers = {}
    local ok, iter, dir_obj = pcall(lfs.dir, dir)
    if not ok or not iter then return false end
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." then
            if name:match("^%.cover%.?") then
                table.insert(covers, dir .. "/" .. name)
            else
                return false
            end
        end
    end
    for _i, cover in ipairs(covers) do os.remove(cover) end
    return lfs.rmdir(dir) and true or false
end

--[[
    Delete every downloaded chapter that belongs to an 18+ series.

    From 0.10.0 on, an 18+ chapter is streamed and never reaches the device, so
    this is about what earlier versions left behind -- and it runs once, the
    first time the server can be reached, rather than on every start.

    Needs the server: which libraries are 18+ is its answer, and a series the
    plugin has never looked at has no remembered one. Nothing is deleted on a
    guess, so a series that cannot be resolved is left alone and picked up on a
    later run.
--]]
function Sync:sweepAdultDownloads(is_manual)
    local _ = self.plugin.i18n._
    local T = self.plugin.i18n.T
    if not self.plugin.api then
        if is_manual then self.plugin:notify(_("Uchiyomi is not configured."), "error") end
        return 0
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        if is_manual then self.plugin:notify(_("Offline: cannot tell which series are 18+ right now."), "error") end
        return 0
    end
    -- Refreshed rather than trusted: this is the one job whose whole output
    -- depends on the answer being current.
    pcall(Adult.libraryIds, self.plugin, true)

    local open_path = self.plugin.ui and self.plugin.ui.document and self.plugin.ui.document.file
    local removed, folders, unresolved = 0, {}, 0
    -- The md5 KOReader's statistics filed each file under, taken while the file
    -- still exists -- after the delete it cannot be computed (uchi/stats).
    local Stats = require("uchi/stats")
    local md5s = {}
    for _i, info in ipairs(self:getDownloadedBookInfos()) do
        if info.path ~= open_path then
            local verdict
            if info.series_id and self.plugin:seriesOpenMode(info.series_id) == "download" then
                verdict = false -- downloaded on purpose: the series was set to "Always download"
            elseif info.series_id then
                verdict = Adult.knownSeries(self.plugin, info.series_id)
                if verdict == nil then
                    local series = self.plugin.api:get_series_quiet(info.series_id)
                    if type(series) == "table" then verdict = Adult.isSeries(self.plugin, series) end
                end
            end
            if verdict == nil then
                unresolved = unresolved + 1
            elseif verdict == true then
                local md5 = Stats.md5(info.path)
                if md5 then md5s[md5] = true end
                self:deleteDownloadedFile(info.path, true)
                removed = removed + 1
                local dir = info.path:match("^(.*)/[^/]+$")
                if dir then folders[dir] = true end
            end
        end
    end
    for dir in pairs(folders) do pcall(self.removeEmptySeriesFolder, self, dir) end
    if removed > 0 then
        logger.info("kouchiyomi: removed", removed, "downloaded 18+ chapter(s)")
    end

    -- KOReader's own statistics outlive the file, so they are cleared from the
    -- same sweep: by md5 for what was just deleted, by series title for what an
    -- earlier version's cleanup deleted long ago.
    local purged = 0
    if self.plugin.settings.purge_adult_stats ~= false then
        local titles = {}
        local ids = {}
        for id in pairs(Adult.libraryIds(self.plugin)) do table.insert(ids, id) end
        if #ids > 0 then
            local ok, got = pcall(self.plugin.api.series_titles_in, self.plugin.api, ids)
            if ok and type(got) == "table" then titles = got end
        end
        if next(titles) or next(md5s) then
            local n, err = Stats.purge(titles, md5s)
            purged = n or 0
            if err then logger.warn("kouchiyomi: statistics not purged:", err) end
        end
    end

    if is_manual then
        local parts = {}
        if removed > 0 then table.insert(parts, T(_("%1 chapter(s) removed"), removed)) end
        if purged > 0 then table.insert(parts, T(_("%1 book(s) cleared from statistics"), purged)) end
        if #parts > 0 then
            self.plugin:notify(table.concat(parts, ", ") .. ". " .. _("Progress stays on Uchiyomi."), "info")
        elseif unresolved > 0 then
            self.plugin:notify(T(_("Nothing to remove; %1 chapter(s) could not be identified."), unresolved), "info")
        else
            self.plugin:notify(_("Nothing 18+ left on this device."), "info")
        end
    end
    return removed, unresolved, purged
end

-- ---------------------------------------------------------------------------
-- Offline library (downloaded chapters, no network)
-- ---------------------------------------------------------------------------

local BOOK_EXTS = { cbz = true, cbr = true, cb7 = true, cbt = true, zip = true, pdf = true, epub = true }

local function is_book_file(name)
    local ext = name:match("%.([%a%d]+)$")
    return ext ~= nil and BOOK_EXTS[ext:lower()] == true
end

function Sync:scanDownloadedFiles(dir, out, depth)
    depth = depth or 0
    if depth > 5 then return end
    local lfs = require("libs/libkoreader-lfs")
    local ok, iter, dir_obj = pcall(lfs.dir, dir)
    if not ok or not iter then return end
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "." then
            local path = dir .. "/" .. name
            local mode = lfs.attributes(path, "mode")
            if mode == "directory" then
                if not name:match("%.sdr$") then self:scanDownloadedFiles(path, out, depth + 1) end
            elseif mode == "file" and is_book_file(name) then
                table.insert(out, path)
            end
        end
    end
end

--- Local-only info about a downloaded chapter.
function Sync:getOfflineBookInfo(filepath)
    local info = { path = filepath }
    info.book_id = self.plugin.settings.matched_books_cache[filepath] or Sidecar.readBookId(filepath)
    local doc_props, custom_props = {}, {}
    local ds = Sidecar.openDocSettings(filepath, false)
    if ds then
        doc_props = ds:readSetting("doc_props") or {}
        custom_props = ds:readSetting("custom_props") or {}
        info.series_id = ds:readSetting("uchiyomi_series_id")
    end
    if not next(doc_props) and not next(custom_props) then
        local cm = Sidecar.loadCustomMetadata(filepath)
        if cm then
            doc_props = cm.doc_props or doc_props
            custom_props = cm.custom_props or custom_props
            info.series_id = info.series_id or cm.uchiyomi_series_id
        end
    end
    info.series = (custom_props.series ~= "" and custom_props.series) or (doc_props.series ~= "" and doc_props.series) or nil
    info.series_index = tonumber(custom_props.series_index) or tonumber(doc_props.series_index)
    info.title = (custom_props.title ~= "" and custom_props.title) or (doc_props.title ~= "" and doc_props.title)
        or filepath:match("([^/\\]+)$") or filepath
    -- A chapter downloaded while the server named files "<Series> - Chapter N" carries that in its sidecar.
    info.title = Labels.stripSeries(info.title, info.series)
    local prog = Sidecar.readLocalProgress(filepath) or {}
    info.page = prog.page
    info.page_count = prog.page_count
    info.percent = prog.percent
    info.finished = prog.finished or false
    if info.book_id then
        local buffered = self.plugin.settings.offline_progress_buffer and self.plugin.settings.offline_progress_buffer[tostring(info.book_id)]
        if buffered and buffered.completed then info.finished = true end
    end
    info.in_progress = not info.finished and ((info.percent or 0) > 0)
    return info
end

function Sync:getDownloadedBookInfos()
    local lfs = require("libs/libkoreader-lfs")
    local seen, candidates = {}, {}
    local function add(path)
        if path and not seen[path] and lfs.attributes(path, "mode") == "file" then
            seen[path] = true
            table.insert(candidates, path)
        end
    end
    local dir = self.plugin.settings.download_dir
    if not dir or dir == "" then dir = G_reader_settings and G_reader_settings:readSetting("home_dir") end
    if dir and dir ~= "" then
        local files = {}
        self:scanDownloadedFiles(dir, files, 0)
        for _i, p in ipairs(files) do add(p) end
    end
    for path in pairs(self.plugin.settings.downloaded_books or {}) do add(path) end
    local infos = {}
    for _i, path in ipairs(candidates) do
        local info = self:getOfflineBookInfo(path)
        if info.book_id then table.insert(infos, info) end
    end
    return infos
end

function Sync:getOfflineSeriesList()
    local by_key, order = {}, {}
    for _i, info in ipairs(self:getDownloadedBookInfos()) do
        local key = info.series or info.title or info.path
        local grp = by_key[key]
        if not grp then
            grp = { series = info.series, key = key, books = {} }
            by_key[key] = grp
            table.insert(order, grp)
        end
        table.insert(grp.books, info)
    end
    for _i, grp in ipairs(order) do
        table.sort(grp.books, function(a, b)
            local ai, bi = a.series_index or math.huge, b.series_index or math.huge
            if ai == bi then return (a.path or "") < (b.path or "") end
            return ai < bi
        end)
        grp.total, grp.unread = 0, 0
        for _i, b in ipairs(grp.books) do
            grp.total = grp.total + 1
            if not b.finished then grp.unread = grp.unread + 1 end
        end
    end
    table.sort(order, function(a, b) return (a.key or ""):lower() < (b.key or ""):lower() end)
    return order
end

return Sync
