--[[
    kouchiyomi: KOReader client for Uchiyomi.

    Browse your Uchiyomi library, download or stream chapters, and keep
    reading progress and page bookmarks in sync in both directions.

    Derived in part from kokomga (KOReader Komga client, MIT, Jim Davis).
--]]

if not unpack then unpack = table.unpack end

-- A plugin update downloaded earlier is installed now, before any of the modules below are loaded (uchi/updater).
local kouchiyomi_installed_from
do
    local src = debug and debug.getinfo and debug.getinfo(1, "S").source or ""
    local root = src:match("^@(.*)/main%.lua$")
    if root then
        local ok, err = pcall(function()
            local f = io.open(root .. "/.update-tmp/.manifest", "rb")
            if not f then return end
            f:close()
            if require("uchi/updater").applyStaged(root) then
                -- What was loaded to do it is the old version: load the new one fresh.
                package.loaded["uchi/updater"] = nil
                require("logger").info("kouchiyomi: installed the staged update")
                kouchiyomi_installed_from = root
            end
        end)
        if not ok then require("logger").warn("kouchiyomi: installing the staged update failed:", tostring(err)) end
    end
end
-- This file was replaced too: the plugin is the new main.lua, run now (KOReader's loader takes what dofile returns).
if kouchiyomi_installed_from then return dofile(kouchiyomi_installed_from .. "/main.lua") end

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local logger = require("logger")

local API = require("uchi/api")
local Cache = require("uchi/cache")
local Sync = require("uchi/sync")
local Bookmarks = require("uchi/bookmarks")
local Stream = require("uchi/stream")
local SettingsMenu = require("uchi/menu")
local Updater = require("uchi/updater")
local Rotation = require("uchi/rotation")
local SleepScreen = require("uchi/sleepscreen")
local i18n = require("uchi/i18n")

local Plugin = WidgetContainer:extend{
    name = "kouchiyomi",
    is_active = false,
    settings = nil,
    api = nil,
}

--[[
    Height/width at which a page stops being a page and becomes a strip.

    Measured across this library rather than guessed: manga sources (Weeb Central, MangaDex, MangaHub,
    TCB Scans and the hentai ones) run 1.40-1.50 with a single page at 1.99, while the webtoon sources
    (Toonily, Manhwa18.cc) sit at a median of ~20 and reach 45. Anything between 2 and 13 is nobody's
    house style, so the threshold sits in that gap with room on both sides.
--]]
local LONG_STRIP_RATIO = 2.5

local DEFAULT_SETTINGS = {
    server_url = "",
    username = "",
    api_token = "",
    opds_token = "",
    -- May 18+ libraries be listed AT ALL when one is opened deliberately. It is
    -- no longer "show 18+ everywhere": the plugin stops asking to be shown 18+
    -- on every listing (home rails, updates, favourites, history, bookmarks,
    -- plain search), which Uchiyomi's `browsable()` then keeps out of them.
    show_adult = false,
    -- Uchiyomi's own "Show 18+": include 18+ in search and every list, not just a library marked 18+. Opt-in.
    show_adult_listings = false,
    -- Limit the browser's catalogue views to one list ("favorites" or a list id; nil = every series). uchi/scope.
    browse_scope = nil,
    browse_scope_name = nil,
    -- Libraries left out of everything this device lists: library id -> name. uchi/hidden.
    hidden_libraries = {},
    shuffle = false,                 -- a running shuffle read: { series_id, seen, library } (uchi/shuffle)
    shuffle_library_last = "",       -- the library last chosen for one ("" = all), offered first
    hidden_series = {},              -- series id -> true, the series of those libraries
    hidden_series_at = 0,
    adult_libraries = {},            -- library id -> true, from /api/libraries
    adult_libraries_at = 0,
    adult_series_cache = {},         -- series id -> true/false, so it is known offline
    -- KOReader's reading statistics keep a row per document ever opened, with
    -- its title and series, and outlive the file. Cleared by the same sweep;
    -- the database is copied to statistics.sqlite3.kouchiyomi-bkp first, once.
    purge_adult_stats = true,
    -- While an 18+ chapter is on screen, hold KOReader's sleep screen at
    -- something that covers the panel. It cannot be done at suspend time -- the
    -- screensaver is painted before a plugin hears about it -- so it is set up
    -- in advance and released when the chapter closes. See uchi/sleepscreen.
    guard_sleep_screen = true,

    open_mode = "download",          -- download | stream | ask
    offer_stream = false,
    stream_adult_libraries = true,   -- a chapter of a series in an 18+ library is always streamed, never downloaded
    series_open_mode = {},           -- series id -> download | stream | ask: a series' own choice, over both of the above
    auto_advance = true,             -- end of chapter: open the next one without asking when it is at hand
    prev_chapter_on_first_page = true, -- turning back from page 1 opens the previous chapter's last page
    read_ahead = 1,                  -- chapters to download in the background after opening one
    delete_read_on_advance = true,   -- drop a finished chapter's file once Uchiyomi has it as read
    -- ...but not the moment you turn the last page. A chapter you just read is
    -- the one you are most likely to want back: turning back from page 1 opens
    -- it, and a catch-up jump can land in it. It is kept this many days first
    -- (0 = straight away, the pre-0.7 behaviour).
    keep_read_chapters_days = 7,
    -- ...and however long ago they were read, the last few chapters finished in
    -- a series stay put. The grace period bounds how LONG a finished chapter
    -- survives; this bounds how MANY, which is the half that keeps a series
    -- you are working through from thinning out behind you (0 = off).
    keep_newest_chapters = 3,
    -- Pass over chapters whose number is not whole (12.5, 7.1) when picking next/previous, reading ahead, catching up
    -- and listing a series' chapters. uchi/wholenum.
    whole_chapters_only = false,
    footer_sync_indicator = true,
    -- Lists shown on the browser's home screen, each as its series' next unread chapters. "favorites" is
    -- Uchiyomi's built-in favourites; the rest are ids of the user's own lists. Names are kept so the
    -- settings page can show them offline.
    home_lists = {},
    home_list_names = {},
    home_list_limit = 8,
    -- rtl | ltr | auto | off. Manga reads right-to-left, so that is the default: the tap zone on the
    -- RIGHT turns FORWARD. "auto" follows the series' own readingDirection, which sounds better than it
    -- is -- Uchiyomi's BFF hardcodes WEBTOON for every owned series (lib/ownedCatalog.ts seriesDto), so
    -- "auto" reads left-to-right on everything, which is what sent this setting to RTL by default.
    reading_direction = "rtl",
    -- Per-document defaults seeded into a chapter's sidecar as it downloads. "leave" means KOReader's own
    -- default stands. Only the ones worth having an opinion about for manga are here: panel zoom is
    -- already on for .cbz (readerhighlight initializeExtSettings) and page crop already defaults to auto
    -- (DKOPTREADER_CONFIG_TRIM_PAGE = 1), so neither needed a knob until you want them OFF.
    -- View mode is the exception that ships with an opinion: KOReader opens a comic in continuous
    -- scroll (koptoptions page_scroll default 1), which is a webtoon's reading, not a manga's. "auto"
    -- decides per series from the shape of the pages -- see LONG_STRIP_RATIO.
    chapter_view_mode = "auto",      -- auto | page | continuous | leave  (kopt_page_scroll)
    long_strip_series = {},          -- series id -> true/false, learned from the pages themselves
    chapter_page_crop = "leave",     -- auto | none | leave         (kopt_trim_page)
    chapter_dithering = "leave",     -- on | off | leave            (kopt_hw_dithering)
    chapter_ui_mirror = "leave",     -- match | off | leave         (invert_ui_layout)
    -- A double-page spread is wider than it is tall and lands as two postage
    -- stamps on a portrait screen. With this on, the page's own shape turns the
    -- screen (and turns it back on the next single page) -- see uchi/rotation.
    auto_rotate_wide_pages = true,
    -- A spread a source served as two pages is fetched as one wide image (uchi/spreads).
    join_split_spreads = true,
    -- On a landscape screen the page you are on is shown with the one after it beside it (uchi/dualpage).
    dual_page_landscape = true,
    -- Which side a tap turns the page forward on, per reading style ("auto" = the natural side for the direction),
    -- and how wide that zone is; unset leaves KOReader's own zones (uchi/tapzones).
    tap_next_side_rtl = "auto",
    tap_next_side_ltr = "auto",
    tap_next_width = nil,
    -- Only the latest chapter read of a series stays in KOReader's history, so a home screen built from it
    -- (SimpleUI) lists a manga once instead of once per chapter (uchi/history).
    one_history_entry_per_series = true,
    -- Which landscape a spread turns to: "follow" is KOReader's own rule (the
    -- one its built-in toggle uses, keeping which way up the device is held),
    -- or force it. Which way puts a Kobo's buttons under your thumb depends on
    -- the edge you hold, so there is nothing to work out -- it is a preference.
    spread_rotation = "follow",      -- follow | cw | ccw

    sync_progress = true,
    sync_bookmarks = true,
    sync_forward = "silent",         -- prompt | silent | disable
    sync_backward = "disable",       -- silent | disable (never asks)
    -- Uchiyomi is on a LATER CHAPTER of the series than the one being opened
    -- (read on the phone, say). Asking is the default: jumping chapters closes
    -- the document that was just deliberately opened, which is too big a move
    -- to make without a word.
    sync_series_catchup = "prompt",  -- prompt | silent | disable
    home_rows = {},                  -- the last rows of Uchiyomi's home, for BookOrbit's widgets (uchi/bookorbit_widget)
    avif_sweep_done = false,         -- chapters with AVIF pages cleared off the device once (Sync:sweepAvifDownloads)
    push_interval = 5,
    reconcile_on_connect = false,   -- opening a chapter already syncs it; see Sync:reconcileDownloaded
    reconcile_last = 0,
    reconcile_default_migrated = false,

    download_dir = "",
    download_to_subfolder = true,
    max_download_gb = 0,

    menu_bar_icon = true,            -- the Uchiyomi tab in KOReader's top menu bar (uchi/menu_pin, uchi/reader_menu)

    cache_covers = true,
    never_update_covers = false,
    show_covers = true,
    view_mode = "list",
    list_rows = 5,

    update_repo = "Squeaks72/kouchiyomi.koplugin",
    update_ref = "main",
    github_token = "",
    update_auto_check = true,        -- checked when the Uchiyomi menu is opened, at most weekly
    update_last_check = 0,
    grid_columns = 3,
    grid_rows = 3,

    library_metadata_cache = {},
    matched_books_cache = {},
    downloaded_books = {},
    offline_progress_buffer = {},
    offline_bookmark_ops = {},
    bookmark_snapshots = {},
    next_chapter_cache = {},
    prev_chapter_cache = {},
    pending_cleanup = {},
    caches_pruned_at = 0,          -- last time the path-keyed caches were swept
}

function Plugin:init()
    self.i18n = i18n
    self:loadSettings()
    self:initAPI()
    self.cache = Cache:new(self)
    self.sync = Sync:new(self)
    self.bookmarks = Bookmarks:new(self)
    self.stream = Stream:new(self)
    self.menu = SettingsMenu:new(self)
    self.updater = Updater:new(self)
    -- The tab has to be in the menu-order files before the menu is first built.
    pcall(require("uchi/menu_pin").ensure, self.settings.menu_bar_icon ~= false)
    self.ui.menu:registerToMainMenu(self)
    self:registerActions()
    local NetworkMgr = require("ui/network/manager")
    -- Once ever, and only when the server can say which libraries are 18+:
    -- clear out chapters a version before 0.10.0 downloaded. Off the critical
    -- path of opening a document, and its own flag makes every later start a
    -- single table lookup.
    -- A sleep screen still held by a session that was killed mid-chapter.
    pcall(SleepScreen.restoreIfStale, self)
    pcall(require("uchi/history").collapse, self)
    pcall(self.sync.sweepAvifDownloads, self.sync)
    pcall(require("uchi/bookorbit_widget").install, self)
    -- A chapter that would not open: catch why (uchi/openguard), and offer the ways out once back in the file manager.
    pcall(require("uchi/openguard").install)
    pcall(require("uchi/openguard").offer, self)
    logger.info("kouchiyomi: initialised")
end

function Plugin:loadSettings()
    --[[
        One settings table for the whole KOReader session, shared by every instance of the plugin. KOReader
        makes a new instance for the file manager and for each document, and for a moment two are alive; with a
        table each, a delayed flush from one wrote its stale copy over what the other had just recorded (a
        "Download & open" lost the chapter from downloaded_books). With one table there is nothing to race.
        Every saved key is read back, not only those with a default: sleep_screen_restore, series_library,
        home_dismissed and the updater's own were written but never read (2026-12-12 audit).
    --]]
    if type(Plugin._shared_settings) == "table" then
        self.settings_file = Plugin._shared_settings_file
        self.settings = Plugin._shared_settings
        require("uchi/sidecar").doc_defaults = function(book)
            return self:docDefaults(book and book.seriesId)
        end
        return
    end
    local path = DataStorage:getSettingsDir() .. "/kouchiyomi.lua"
    self.settings_file = LuaSettings:open(path)
    self.settings = {}
    for k, v in pairs(self.settings_file.data or {}) do self.settings[k] = v end
    for k, v in pairs(DEFAULT_SETTINGS) do
        if self.settings[k] == nil then self.settings[k] = v end
    end
    Plugin._shared_settings = self.settings
    Plugin._shared_settings_file = self.settings_file

    -- 0.12.2 turned reconcile-on-connect off by default (it was a blocking request per downloaded chapter
    -- on every Wi-Fi connect). Saved settings carry the old default, so flip it once.
    if not self.settings.reconcile_default_migrated then
        self.settings.reconcile_on_connect = false
        self.settings.reconcile_default_migrated = true
    end

    -- Up to v0.2.0 this was `auto_reading_direction`, a checkbox meaning "follow the series". Following
    -- the series is what read every manga left-to-right, so an install that had it on lands on the new
    -- RTL default; one that had deliberately turned it off still has KOReader left alone.
    if self.settings_file:readSetting("reading_direction") == nil then
        local legacy = self.settings_file:readSetting("auto_reading_direction")
        self.settings.reading_direction = (legacy == false) and "off" or "rtl"
    end
    -- A function, not a table: what a chapter should be seeded with depends on which series it belongs
    -- to, and uchi/sidecar is the only place that knows that at download time.
    require("uchi/sidecar").doc_defaults = function(book)
        return self:docDefaults(book and book.seriesId)
    end
end

--[[
    What `inverse_reading_order` an Uchiyomi chapter should open with: true = right-to-left, false =
    left-to-right, nil = whatever KOReader would have done.

    `dir` is the series' readingDirection when we have one, and only "auto" consults it.
--]]
--[[
    How a chapter opens (download | stream | ask): Settings > Reading > "When tapping a chapter", except that a
    chapter of a series in an 18+ library is always streamed (Settings > Reading > "Stream 18+ library chapters",
    on by default), so nothing from those libraries lands on the device. Only the LIBRARY decides: the age rating
    and per-series overrides that hide a series elsewhere do not come into it. `series` is optional; without it
    the series is looked up. `offline_only` never asks the server (an unknown series then counts as not 18+).
--]]
--- A series' own open mode (download | stream | ask), or nil when it follows the settings.
function Plugin:seriesOpenMode(series_id)
    local t = self.settings.series_open_mode
    local m = series_id ~= nil and type(t) == "table" and t[tostring(series_id)] or nil
    if m == "download" or m == "stream" or m == "ask" then return m end
    return nil
end

function Plugin:setSeriesOpenMode(series_id, mode)
    if series_id == nil then return end
    if type(self.settings.series_open_mode) ~= "table" then self.settings.series_open_mode = {} end
    self.settings.series_open_mode[tostring(series_id)] = mode
    self:saveSettings()
end

function Plugin:openModeFor(book, series, offline_only)
    local own = book and self:seriesOpenMode(book.seriesId or book.series_id or (series and series.id))
    if own then return own end
    local mode = self.settings.open_mode or "download"
    if self.settings.stream_adult_libraries == false or not book then return mode end
    local ok, in_adult = pcall(require("uchi/adult").inAdultLibrary, self, book.seriesId or book.series_id, series, offline_only)
    if ok and in_adult == true then return "stream" end
    return mode
end

function Plugin:wantInverseReadingOrder(dir)
    local mode = self.settings and self.settings.reading_direction or "rtl"
    if mode == "rtl" then return true end
    if mode == "ltr" then return false end
    if mode == "auto" then
        if dir == "RIGHT_TO_LEFT" then return true end
        if dir == "LEFT_TO_RIGHT" then return false end
        return nil          -- WEBTOON, or no metadata at all: not our call to make
    end
    return nil              -- "off"
end

--[[
    Whether this document's pages are long strips (a webtoon) rather than pages (manga), by measuring
    them. Returns nil when the document cannot say.

    Three pages, not one: a cover or a credits page is often a normal page in an otherwise long-strip
    chapter -- the sampling of this library turned up a 1.79 among Manhwa18.cc's ~20s -- so the middle
    value decides and a single odd page cannot swing it.
--]]
local function measureLongStrip(doc)
    if not (doc and doc.getNativePageDimensions and doc.getPageCount) then return nil end
    local ok, count = pcall(doc.getPageCount, doc)
    if not ok or not count or count < 1 then return nil end
    local ratios = {}
    for _i, pageno in ipairs({ 1, math.ceil(count / 2), count }) do
        local got, dim = pcall(doc.getNativePageDimensions, doc, pageno)
        if got and dim and dim.w and dim.h and dim.w > 0 then
            table.insert(ratios, dim.h / dim.w)
        end
    end
    if #ratios == 0 then return nil end
    table.sort(ratios)
    return ratios[math.ceil(#ratios / 2)] >= LONG_STRIP_RATIO
end

-- Exposed for tests/settings.lua: the threshold and the median-of-three are the parts that would go
-- wrong quietly, reading a whole library in the wrong mode without erroring once.
Plugin._measureLongStrip = measureLongStrip

--[[
    Whether the reader's own furniture -- the progress bar, and the layout mirroring KOReader applies
    inside the reader -- should be flipped to match right-to-left reading. nil = leave KOReader alone.

    "match" follows the page turning direction, so it says nothing when the direction is itself being
    left alone or when "auto" has no series metadata to go on.
--]]
function Plugin:wantInvertUILayout(dir)
    local mode = self.settings and self.settings.chapter_ui_mirror or "leave"
    if mode == "match" then return self:wantInverseReadingOrder(dir) end
    if mode == "off" then return false end
    return nil
end

--[[
    The doc settings a freshly downloaded chapter should start life with, as KOReader's own sidecar keys.

    Seeded at download time (uchi/sidecar) rather than applied after opening, because KOReader reads all
    of these in ReaderView/ReaderZooming onReadSettings -- a chapter that arrives with them set is right
    on the first paint, with no toggle, no re-render and no notification. A chapter already on the device
    has its own values from the last time it was closed, so only reading direction (which this plugin
    enforces on open) reaches back to those.
--]]
function Plugin:docDefaults(series_id)
    local s = self.settings or {}
    local t = {}

    local rtl = self:wantInverseReadingOrder()
    if rtl ~= nil then t.inverse_reading_order = rtl end

    -- KOReader opens a fresh comic in continuous (scroll) view: koptoptions' page_scroll defaults to 1.
    -- That is right for a webtoon's long strips and wrong for manga pages, which want one page per turn.
    --
    -- "auto" can only seed a series it has already seen: the shape of the pages is not knowable until a
    -- chapter is open. The first chapter of a series therefore opens on KOReader's default and is
    -- corrected in the open hook, which records the answer; every chapter downloaded after that arrives
    -- already right.
    local view = s.chapter_view_mode
    if view == "auto" then
        local long = series_id and (s.long_strip_series or {})[series_id]
        if long ~= nil then t.kopt_page_scroll = long and 1 or 0 end
    elseif view == "page" then t.kopt_page_scroll = 0
    elseif view == "continuous" then t.kopt_page_scroll = 1 end

    -- trim_page: 3 = none, 1 = auto (koptoptions L99-110). Auto is already the global default; "none" is
    -- here for full-bleed colour pages, where cropping eats art that reaches the edge.
    if s.chapter_page_crop == "auto" then t.kopt_trim_page = 1
    elseif s.chapter_page_crop == "none" then t.kopt_trim_page = 3 end

    -- Hardware dithering: the Libra 2 (Mk7) can do it, and scan gradients band badly without it.
    if s.chapter_dithering == "on" then t.kopt_hw_dithering = 1
    elseif s.chapter_dithering == "off" then t.kopt_hw_dithering = 0 end

    local mirror = self:wantInvertUILayout()
    if mirror ~= nil then t.invert_ui_layout = mirror end

    return t
end

--[[
    Record the settings, and write the file soon rather than now.

    Copying into the LuaSettings object is a table assignment; `flush()`
    serialises the WHOLE table and writes it to the device. This is called from
    about fifty places, several of them per page turn (the offline progress
    buffer, the next-chapter cache, an 18+ verdict), and the table holds caches
    that grow with the library -- so on a Kobo the flush was the most expensive
    thing a page turn did.

    The writes are coalesced into one, a couple of seconds later. Anything that
    must not be lost forces it: closing a document, suspending, and KOReader's
    own FlushSettings. That also closes the window in which a delayed flush
    from the instance of a document just closed could write its copy of the
    table over a newer one.
--]]
function Plugin:saveSettings(immediate)
    if not self.settings_file then return end
    for k, v in pairs(self.settings) do self.settings_file:saveSetting(k, v) end
    -- A setting cleared to nil is cleared in the file too, or loadSettings would bring it back.
    local stale
    for k in pairs(self.settings_file.data or {}) do
        if self.settings[k] == nil then stale = stale or {}; table.insert(stale, k) end
    end
    for _i, k in ipairs(stale or {}) do self.settings_file:delSetting(k) end
    if immediate then
        Plugin._flush_pending = nil
        pcall(function() self.settings_file:flush() end)
        return
    end
    -- On the class: one pending flush per reader, not per document.
    if Plugin._flush_pending then return end
    Plugin._flush_pending = true
    local file = self.settings_file
    UIManager:scheduleIn(2, function()
        if not Plugin._flush_pending then return end
        Plugin._flush_pending = nil
        -- The one shared file (see loadSettings), whichever instance asked.
        pcall(function() (Plugin._shared_settings_file or file):flush() end)
    end)
end

function Plugin:flushSettings()
    self:saveSettings(true)
end

--- KOReader asks everything to write itself out (before suspend, before exit).
function Plugin:onFlushSettings()
    self:flushSettings()
end

--[[
    Drop what the caches no longer need.

    Every one of these is keyed by something that outlives what it describes, so
    they only ever grew: a path that was deleted, a chapter id whose file went
    with the storage cap. The whole table is serialised on every flush, so their
    size is paid for over and over. Runs at most daily, off the critical path.
--]]
function Plugin:pruneCaches()
    local now = os.time()
    if now - (tonumber(self.settings.caches_pruned_at) or 0) < 24 * 60 * 60 then return end
    local lfs = require("libs/libkoreader-lfs")
    local dropped = 0
    -- Keyed by path: gone is gone.
    for _i, key in ipairs({ "matched_books_cache", "downloaded_books" }) do
        local t = self.settings[key]
        if type(t) == "table" then
            for path in pairs(t) do
                if type(path) ~= "string" or lfs.attributes(path, "mode") ~= "file" then
                    t[path] = nil
                    dropped = dropped + 1
                end
            end
        end
    end
    -- Keyed by chapter id, and only useful while that chapter is on the device:
    -- the snapshot is the "what it looked like last time" side of the bookmark
    -- merge, and there is nothing left to merge for a chapter that has gone.
    -- Only past a size where it is worth the lookups.
    local snaps = self.settings.bookmark_snapshots
    if type(snaps) == "table" then
        local n = 0
        for _k in pairs(snaps) do n = n + 1 end
        if n > 200 then
            for book_id in pairs(snaps) do
                if not self.sync:getLocalPathForBookId(book_id) then
                    snaps[book_id] = nil
                    dropped = dropped + 1
                end
            end
        end
    end
    -- Answers the server can give again. Cheaper to forget the lot than to
    -- track which are still reachable.
    for _i, key in ipairs({ "next_chapter_cache", "prev_chapter_cache" }) do
        local t = self.settings[key]
        if type(t) == "table" then
            local n = 0
            for _k in pairs(t) do n = n + 1 end
            if n > 500 then self.settings[key] = {}; dropped = dropped + n end
        end
    end
    self.settings.caches_pruned_at = now
    self:saveSettings(true)
    if dropped > 0 then logger.info("kouchiyomi: pruned", dropped, "stale cache entr(ies)") end
end

function Plugin:initAPI()
    local s = self.settings
    if s.server_url ~= "" and s.api_token ~= "" then
        self.api = API:new(s.server_url, {
            api_token = s.api_token,
            username = s.username,
            opds_token = s.opds_token,
            show_adult = s.show_adult,
            reveal_all = s.show_adult_listings,
            settings = s,
        })
    else
        self.api = nil
    end
end

function Plugin:registerActions()
    Dispatcher:registerAction("kouchiyomi_browser", {
        category = "none", event = "KouchiyomiBrowser", title = i18n._("Uchiyomi browser"), general = true,
    })
    Dispatcher:registerAction("kouchiyomi_shuffle", {
        category = "none", event = "KouchiyomiShuffle", title = i18n._("Uchiyomi: shuffle read"), general = true,
    })
    Dispatcher:registerAction("kouchiyomi_shuffle_skip", {
        category = "none", event = "KouchiyomiShuffleSkip", title = i18n._("Uchiyomi: shuffle to a different series"), reader = true,
    })
    Dispatcher:registerAction("kouchiyomi_sync", {
        category = "none", event = "KouchiyomiSync", title = i18n._("Uchiyomi: sync this chapter"), reader = true,
    })
    -- Bindable under Gestures / Profiles like any other action. KOReader's own
    -- "Toggle orientation" does the same turn; this one also tells the
    -- wide-page rotation to stop arguing with the hand that just turned it.
    Dispatcher:registerAction("kouchiyomi_toggle_rotation", {
        category = "none", event = "KouchiyomiToggleRotation", title = i18n._("Uchiyomi: portrait / landscape"), reader = true,
    })
    Dispatcher:registerAction("kouchiyomi_auto_rotate", {
        category = "none", event = "KouchiyomiAutoRotate", title = i18n._("Uchiyomi: rotate for wide pages on/off"), reader = true,
    })
end

function Plugin:onKouchiyomiBrowser()
    self.menu:openBrowser(false)
    return true
end

function Plugin:onKouchiyomiShuffle()
    require("uchi/shuffle").go(self)
    return true
end

--- Another series of the library the open chapter is in; this starts a shuffle read if one is not running.
function Plugin:onKouchiyomiShuffleSkip()
    local ctx = require("uchi/reader_menu").chapterContext(self)
    if not (ctx and ctx.series_id) then
        self:notify(i18n._("This is not a Uchiyomi chapter."), "info")
        return true
    end
    require("uchi/shuffle").go(self, ctx.series_id)
    return true
end

function Plugin:onKouchiyomiSync()
    if self.ui and self.ui.document then
        self.sync:pullProgress(self.ui, true)
        self.bookmarks:syncOpenDocument(self.ui, true)
    end
    return true
end

--- Turn the screen the other way. Whatever the reader turns by hand becomes
-- the orientation a spread comes back to, so this does not fight the next page.
function Plugin:onKouchiyomiToggleRotation()
    local now = Rotation.current()
    if now == nil then return true end
    local want, from = Rotation.toggleTo(now, self.settings.spread_rotation, self.rotation_manual_from)
    self.rotation_manual_from = from
    -- Deliberately not ours: onSetRotationMode below sees a rotation it did not
    -- ask for and stands the wide-page rotation down, as for any turn by hand.
    self.rotation_set = nil
    Rotation.apply(self.ui, want, false)
    return true
end

--- Every rotation passes through here on its way to ReaderView. No return
-- value: the event has further to go.
function Plugin:onSetRotationMode(mode)
    -- A streamed chapter is not a document, so there is no reader to be "active": its viewer redraws itself
    -- (a landscape screen shows two pages), and has to hear about the turn from here.
    pcall(function() require("uchi/stream").onRotation() end)
    if not self.is_active then return end
    pcall(Rotation.observe, self, mode)
end

function Plugin:onKouchiyomiAutoRotate()
    local on = self.settings.auto_rotate_wide_pages == false
    self.settings.auto_rotate_wide_pages = on
    self:saveSettings()
    if not on then
        Rotation.restore(self)
    elseif self.is_active and self.ui and self.ui.view and self.ui.view.state then
        self.rotation_hold = nil
        -- On now: the page already on screen gets the same look the next one would.
        pcall(Rotation.forPage, self, self.ui.view.state.page)
    end
    self:notify(on and i18n._("Rotating for wide pages.") or i18n._("Not rotating for wide pages."), "info")
    return true
end

--- Plain-text state dump for Tools > Uchiyomi > Diagnostics.
function Plugin:diagnosticsText()
    local NetworkMgr = require("ui/network/manager")
    local meta_ok, meta = pcall(dofile, self.path .. "/_meta.lua")
    local lines = {
        "kouchiyomi " .. tostring(meta_ok and meta and meta.version or "?"),
        "Server: " .. ((self.settings.server_url ~= "" and self.settings.server_url) or "not set")
            .. (self.api and "" or " (no API token)"),
        "Online: " .. tostring(NetworkMgr:isOnline()),
        "Download folder: " .. tostring(self:getDownloadDir() or "?"),
    }
    local ui = self.ui
    local file = ui and ui.document and ui.document.file
    if file then
        local id = self.sync:getOrMatchBook(file)
        table.insert(lines, "")
        table.insert(lines, "Open file: " .. file)
        table.insert(lines, "Linked to Uchiyomi book: " .. tostring(id or "NOT LINKED"))
        table.insert(lines, "Inside download folder: " .. tostring(self.sync:isUnderDownloadDir(file)))
        if self.autolink_failure then table.insert(lines, "Auto-link: " .. self.autolink_failure) end
        table.insert(lines, "End-of-chapter hook installed: " .. tostring(ui.status ~= nil and ui.status._kouchiyomi_hooked == true))
        local paging = ui.paging or ui.rolling
        table.insert(lines, "Start-of-chapter hook installed: " .. tostring(paging ~= nil and paging._kouchiyomi_prev_hooked == true)
            .. (self.last_start_of_chapter and ("  (last: " .. self.last_start_of_chapter .. ")") or ""))
        if ui.status and ui.status.orig_onEndOfBook ~= nil then
            table.insert(lines, "ANOTHER plugin also hooks end of book (kokomga?) -- ours now runs first")
        end
        pcall(function()
            local PluginLoader = require("pluginloader")
            local names = {}
            for name in pairs(PluginLoader.loaded_plugins or {}) do
                if name:lower():find("komga") or name:lower():find("uchi") then table.insert(names, name) end
            end
            table.sort(names)
            table.insert(lines, "Related plugins loaded: " .. table.concat(names, ", "))
        end)
        table.insert(lines, "Last end-of-chapter outcome: " .. tostring(self.last_end_of_chapter or "none yet in this chapter"))
        table.insert(lines, "Last series catch-up outcome: " .. tostring(self.last_catchup or "not asked in this chapter"))
        local page = ui.view and ui.view.state and ui.view.state.page
        local total = ui.document.getPageCount and ui.document:getPageCount()
        table.insert(lines, "Page: " .. tostring(page) .. " / " .. tostring(total))
        local aspect = page and Rotation.pageAspect(ui.document, page)
        table.insert(lines, "Rotation: " .. tostring(Rotation.current())
            .. "  this page w/h: " .. (aspect and string.format("%.2f", aspect) or "?")
            .. (aspect and aspect >= Rotation.WIDE_PAGE_RATIO and " (wide)" or "")
            .. "  turned for a spread from: " .. tostring(self.rotation_base or "no")
            .. "  standing down at wide=" .. tostring(self.rotation_hold)
            .. "  spread turns: " .. tostring(self.settings.spread_rotation or "follow"))
    else
        table.insert(lines, "")
        table.insert(lines, "No document open.")
    end
    local n = 0
    for _ in pairs(self.settings.matched_books_cache or {}) do n = n + 1 end
    table.insert(lines, "")
    table.insert(lines, "Linked files known: " .. n)
    table.insert(lines, "Pending offline progress: " .. self.sync:countOfflineBuffer())
    table.insert(lines, "Pending offline bookmarks: " .. self.bookmarks:countOffline())
    table.insert(lines, "Background downloads running: " .. self.sync:backgroundJobCount())
    local pc = 0
    for _ in pairs(self.settings.pending_cleanup or {}) do pc = pc + 1 end
    table.insert(lines, "Finished chapters awaiting cleanup: " .. pc)
    local keep = tonumber(self.settings.keep_read_chapters_days) or 0
    local newest = tonumber(self.settings.keep_newest_chapters) or 0
    table.insert(lines, "Read ahead: " .. tostring(self.settings.read_ahead)
        .. "  Delete when read: " .. tostring(self.settings.delete_read_on_advance ~= false)
        .. (keep > 0 and (" after " .. keep .. "d") or " straight away")
        .. (newest > 0 and ("  Always keep last read: " .. newest .. "/series") or "")
        .. "  Auto-advance: " .. tostring(self.settings.auto_advance ~= false))
    local text = table.concat(lines, "\n")
    logger.info("kouchiyomi diagnostics:\n" .. text)
    return text
end

function Plugin:notify(message, kind)
    if kind == "error" then logger.warn("kouchiyomi:", message) else logger.info("kouchiyomi:", message) end
    UIManager:show(InfoMessage:new{ text = "[Uchiyomi] " .. message, timeout = kind == "error" and 5 or 3 })
end

function Plugin:getDownloadDir()
    if self.settings.download_dir and self.settings.download_dir ~= "" then
        return self.settings.download_dir
    end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if home and home ~= "" then
        local dir = home .. "/Uchiyomi"
        pcall(function() require("util").makePath(dir .. "/") end)
        return dir
    end
    self:notify(i18n._("Set a home folder in KOReader (or a download folder in the plugin settings) first."), "error")
    return nil
end

function Plugin:addToMainMenu(menu_items)
    menu_items.kouchiyomi = {
        text = "Uchiyomi",
        sorting_hint = "search",
        keep_menu_open = true,
        sub_item_table_func = function() return self.menu:createMainMenu() end,
    }
    if require("uchi/reader_menu").enabled(self) then
        -- A tab that acts as a button, like the reader's file browser tab; uchi/menu_pin lists it in the menu bar.
        menu_items.kouchiyomi_tab = {
            icon = require("uchi/reader_menu").iconName(self.path),
            remember = false,
            callback = function() require("uchi/reader_menu").onTab(self) end,
        }
    end
end

-- ---------------------------------------------------------------------------
-- Reader lifecycle
-- ---------------------------------------------------------------------------

function Plugin:onReaderReady()
    local ui = self.ui
    local filepath = ui and ui.document and ui.document.file
    local _ = i18n._
    local T = i18n.T
    self.is_active = true
    self.current_book_id = filepath and self.sync:getOrMatchBook(filepath) or nil
    self.last_pushed_page = ui and ui.view and ui.view.state and ui.view.state.page or 1
    -- Where this chapter opened, or where the plugin itself last put it: until the reader turns away from
    -- here, a push on close or sleep would only repeat what is known and could overwrite a newer page the
    -- phone wrote (or mark read a chapter left on its last page under a streamed one, 2026-12-11).
    Sync.setBaseline(self, self.last_pushed_page)
    self.last_end_of_chapter = nil
    self.last_start_of_chapter = nil
    local NetworkMgr = require("ui/network/manager")

    -- A chapter that reached the device some other way (syncthing, USB) is
    -- not linked yet; try to bind it by folder and file name.
    if not self.current_book_id and filepath and self.api and self.sync:isUnderDownloadDir(filepath) and NetworkMgr:isOnline() then
        local ok, id, book_or_err = pcall(self.sync.autoLinkFile, self.sync, filepath)
        if ok and id then
            self.current_book_id = id
            self:notify(T(_("Linked to Uchiyomi: %1"), Sync.book_title(book_or_err)), "info")
        else
            self.autolink_failure = ok and tostring(book_or_err) or ("error: " .. tostring(id))
            logger.warn("kouchiyomi: auto-link failed for", filepath, self.autolink_failure)
        end
    end

    -- End-of-book hook. We wrap whatever handler is on the status module at
    -- this moment, which may already be another plugin's wrapper (kokomga
    -- uses the very same trick and loads before us alphabetically); ours
    -- runs first and only defers to it when we decline. Every way this can
    -- decline is recorded (Tools > Uchiyomi > Diagnostics).
    if ui.status and not ui.status._kouchiyomi_hooked then
        ui.status._kouchiyomi_hooked = true
        local previous = ui.status.onEndOfBook
        ui.status._kouchiyomi_previous_onEndOfBook = previous
        ui.status.onEndOfBook = function(this, ...)
            local args = { ... }
            local show_native = function()
                if previous then previous(this, unpack(args)) end
            end
            if self:_handleEndOfBook(ui, show_native) then
                -- handled: the event stops here and onEndOfBook below never
                -- runs, so leave no marker behind for the next event
                self._eob_fell_through = nil
                return true
            end
            -- Falling through: the next handler (another plugin's or
            -- KOReader's own) runs; onEndOfBook below must not run again.
            self._eob_fell_through = true
            if previous then return previous(this, ...) end
        end
    end

    -- Back past the first page opens the previous chapter (see below).
    self:_installPrevChapterHook(ui)
    -- Landscape shows two pages side by side; installed after the hook above so a turn it does not
    -- handle (back from the first page) still reaches the previous-chapter logic.
    pcall(require("uchi/dualpage").install, self, ui)
    -- Tap zones follow Settings > Reading > Tap zones (uchi/tapzones).
    pcall(require("uchi/tapzones").install, self, ui)

    -- Something asked to open this document at a given page: a bookmark tapped
    -- in the browser, a turn back into the previous chapter (pending_goto_last:
    -- the last page, whose number is only knowable here), or a catch-up jump to
    -- where Uchiyomi left off. Claimed before anything can return early, so a
    -- request never leaks into the document opened after this one -- and on the
    -- class, because the instance that made it is gone by the time we run.
    local goto_page = Sync.claimGoto(filepath)
    if goto_page == "last" then
        local last = ui.document and ui.document.getPageCount and ui.document:getPageCount()
        goto_page = (last and last > 0) and last or nil
    end
    if goto_page then
        Sync.setBaseline(self, goto_page)
        UIManager:nextTick(function()
            local Event = require("ui/event")
            UIManager:broadcastEvent(Event:new("GotoPage", goto_page))
        end)
    end

    if not self.current_book_id then return end

    -- Reading direction. Chapters downloaded from here are seeded at download time (uchi/sidecar), so
    -- this is the path that catches everything already on the device -- and the one that turns RTL back
    -- off if the setting changes. `onToggleReadingOrder(want)` is a no-op when it already matches, so a
    -- chapter that opened right the first time never shows the "RTL page turning." toast.
    pcall(function()
        local Sidecar = require("uchi/sidecar")
        local ds = Sidecar.openDocSettings(filepath, false)
        local dir = ds and ds:readSetting("uchiyomi_reading_direction")
        if not dir then
            local cm = Sidecar.loadCustomMetadata(filepath)
            dir = cm and cm.uchiyomi_reading_direction
        end
        local want = self:wantInverseReadingOrder(dir)
        if want ~= nil and ui.view then
            ui.view:onToggleReadingOrder(want)
            if ui.doc_settings then ui.doc_settings:saveSetting("inverse_reading_order", want) end
        end

        -- Same reach-back as the direction, and the same shape of call: onToggleUILayoutMiroring takes
        -- an explicit boolean and does nothing when it already matches. (The upstream method name is
        -- misspelled with one r -- readerview.lua L1003 -- so this is not a typo to fix.)
        local mirror = self:wantInvertUILayout(dir)
        if mirror ~= nil and ui.view and ui.view.onToggleUILayoutMiroring then
            ui.view:onToggleUILayoutMiroring(mirror)
            if ui.doc_settings then ui.doc_settings:saveSetting("invert_ui_layout", mirror) end
        end

        -- View mode reaches back into chapters downloaded before the setting existed, because it has a
        -- clean event to do it with. The other seeded defaults (crop, dithering) need the document
        -- re-rendered, so they only apply to chapters downloaded from here on.
        local scroll = self.settings.chapter_view_mode
        local want_scroll
        if scroll == "auto" then
            want_scroll = measureLongStrip(ui.document)
            if want_scroll ~= nil then
                -- Remembered per series so the rest of its chapters can be seeded at download time
                -- instead of each one being measured and flipped on its first open.
                local sid = ds and ds:readSetting("uchiyomi_series_id")
                if sid and (self.settings.long_strip_series or {})[sid] ~= want_scroll then
                    self.settings.long_strip_series = self.settings.long_strip_series or {}
                    self.settings.long_strip_series[sid] = want_scroll
                    self:saveSettings()
                    require("uchi/sidecar").doc_defaults = function(book)
                        return self:docDefaults(book and book.seriesId)
                    end
                end
            end
        elseif scroll == "page" or scroll == "continuous" then
            want_scroll = scroll == "continuous"
        end
        if want_scroll ~= nil and ui.view then
            if ui.view.page_scroll ~= want_scroll then
                local Event = require("ui/event")
                ui:handleEvent(Event:new("SetScrollMode", want_scroll))
                -- onSetScrollMode does not persist it; without this the next open reverts.
                if ui.doc_settings then ui.doc_settings:saveSetting("kopt_page_scroll", want_scroll and 1 or 0) end
            end
        end
    end)

    --[[
        Catching up with the server, once the page is on screen.

        Every call below is synchronous HTTP on the UI thread, and each can
        block for as long as its timeout allows: this was six to ten round trips
        between opening a chapter and being able to read it, which on a weak
        link is a reader staring at a frozen device. None of it is needed to
        show the page. The only thing that changes for the reader is that a
        catch-up prompt arrives a moment after the page rather than before it.
    --]]
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr:isOnline() then
        UIManager:scheduleIn(1.5, function()
            -- The document may have been closed, or swapped for another, while
            -- this was waiting.
            if not self.is_active then return end
            if not (self.ui and self.ui.document and self.ui.document.file == filepath) then return end
            if next(self.settings.offline_progress_buffer or {}) then self.sync:flushOfflineProgress(false) end
            self.bookmarks:flushOffline()
            -- Not when we were told where to open: that page IS the answer, and
            -- asking the server again would only argue with it.
            if not goto_page then self.sync:syncOnOpen(ui) end
            self.bookmarks:syncOpenDocument(ui, false)
            -- The chapter we just moved on from may go now that Uchiyomi has it.
            pcall(self.sync.processCleanup, self.sync)
            -- And the sleep guard, for a series nothing was known about above.
            pcall(SleepScreen.forPath, self, filepath)
        end)
    end
    self:_installFooterIndicator(ui)
    -- Streaming means an 18+ chapter is normally never a document at all; this
    -- is for a device where that was turned off, and for one that still has
    -- chapters an older version downloaded. Answered from what is already known
    -- so it cannot block: it has to be settled before the power button can be
    -- pressed, and the deferred pass below settles the unknown case.
    pcall(SleepScreen.forPath, self, filepath, true)
    -- The page this chapter opens on may itself be a spread, and PageUpdate is
    -- not guaranteed to have fired for it by now.
    UIManager:nextTick(function()
        if not self.is_active then return end
        pcall(Rotation.forPage, self, ui.view and ui.view.state and ui.view.state.page)
    end)
    -- Last of all, and at most once a day: the caches that only ever grew.
    UIManager:scheduleIn(20, function()
        if self.is_active then pcall(self.pruneCaches, self) end
    end)
    -- Read ahead once the first page is on screen: remember the next chapter
    -- (for when Wi-Fi is gone later) and fetch the next N in the background.
    UIManager:scheduleIn(4, function()
        if not self.is_active or not self.current_book_id then return end
        if not NetworkMgr:isOnline() then return end
        local ok, err = pcall(self.sync.readAhead, self.sync, self.current_book_id, self.settings.read_ahead)
        if not ok then logger.warn("kouchiyomi: read-ahead failed:", tostring(err)) end
    end)
end

--- "⇅3" (changes waiting to sync) and "↓1" (background downloads) in
-- KOReader's footer, only while something is pending.
function Plugin:_installFooterIndicator(ui)
    if self.settings.footer_sync_indicator == false then return end
    local footer = ui and ui.footer
    if not footer or not footer.addAdditionalFooterContent or self._footer_fn then return end
    self._footer_fn = function()
        local parts = {}
        local n = self.sync:countOfflineBuffer() + self.bookmarks:countOffline()
        if n > 0 then table.insert(parts, "\u{21C5}" .. n) end
        local jobs = self.sync:backgroundJobCount()
        if jobs > 0 then table.insert(parts, "\u{2193}" .. jobs) end
        return table.concat(parts, " ")
    end
    pcall(footer.addAdditionalFooterContent, footer, self._footer_fn)
end

function Plugin:_removeFooterIndicator()
    local footer = self.ui and self.ui.footer
    if self._footer_fn and footer and footer.removeAdditionalFooterContent then
        pcall(footer.removeAdditionalFooterContent, footer, self._footer_fn)
    end
    self._footer_fn = nil
end

--[[
    Where the reader is, precisely enough to tell "the page turned" from "the
    turn had nowhere to go". A backward turn at the very start of a document
    changes nothing at all, which is how the start of a chapter is recognised:
    KOReader raises EndOfBook at the end but has no event for the other end --
    ReaderPaging:onGotoPageRel simply leaves the view where it is.
--]]
local function position_key(module)
    local view = module.view
    if not view then return nil end
    if module.current_pos ~= nil then       -- ReaderRolling (epub and friends)
        return table.concat({ "r", tostring(module.current_pos), tostring(module.current_page) }, ":")
    end
    if view.page_scroll and view.page_states then
        local first = view.page_states[1]
        if not first then return nil end
        return table.concat({ "s", tostring(first.page),
            tostring(first.visible_area and first.visible_area.y), tostring(#view.page_states) }, ":")
    end
    local va = view.visible_area
    return table.concat({ "p", tostring(module.current_page),
        tostring(va and va.x), tostring(va and va.y) }, ":")
end

--[[
    Every backward page turn -- the swipe, the tap zone and the page keys alike
    -- reaches the paging module through onGotoViewRel(-1), so that one call is
    wrapped: if it moved nothing, the reader was on the first page and asked to
    go further back, which is our cue to open the previous chapter.

    Deliberately not KOReader's "go back" gesture or a new gesture of our own:
    the ask is for the page turn itself to carry on across the chapter break,
    the way it does at the other end.
--]]
function Plugin:_installPrevChapterHook(ui)
    local module = ui and (ui.paging or ui.rolling)
    if not module or module._kouchiyomi_prev_hooked then return end
    module._kouchiyomi_prev_hooked = true
    local orig = module.onGotoViewRel
    if type(orig) ~= "function" then return end
    module.onGotoViewRel = function(this, diff, no_page_turn, ...)
        -- no_page_turn = true is ReaderSearch asking "would this turn a page?";
        -- it is not a reader going anywhere. (When a key event calls this, the
        -- second argument is the key object, hence the explicit == true.)
        local backwards = type(diff) == "number" and diff < 0 and no_page_turn ~= true
        local before = backwards and position_key(this) or nil
        local ret = orig(this, diff, no_page_turn, ...)
        if before and before == position_key(this) then
            self:_handleStartOfBook(ui)
        end
        return ret
    end
end

--- The start-of-chapter decision, the mirror of _handleEndOfBook: hand over to
-- the previous chapter when this is a linked Uchiyomi chapter and the setting
-- is on, and otherwise leave the turn as the no-op it already was.
function Plugin:_handleStartOfBook(ui)
    if self.settings.prev_chapter_on_first_page == false then return end
    if not self.is_active or not self.current_book_id then
        self.last_start_of_chapter = self.is_active and "not a Uchiyomi chapter" or "plugin inactive"
        return
    end
    if self._prev_chapter_busy then return end
    self._prev_chapter_busy = true
    -- Released on the next tick, not at the end of this call: a download or a
    -- wait for one returns straight away and must not wedge the hook shut.
    UIManager:nextTick(function() self._prev_chapter_busy = false end)
    local ok, handled, reason = pcall(self.sync.openPreviousChapter, self.sync, ui)
    if not ok then
        self.last_start_of_chapter = "error: " .. tostring(handled)
        logger.warn("kouchiyomi: previous-chapter handler failed:", tostring(handled))
        self:notify(i18n.T(i18n._("Could not open the previous chapter: %1"), tostring(handled)), "error")
    elseif handled then
        self.last_start_of_chapter = "handled"
    else
        self.last_start_of_chapter = "declined: " .. tostring(reason)
    end
end

--- The end-of-chapter decision. Returns true when we took over (our dialog
-- or auto-advance), false to let KOReader's end-of-document action run.
function Plugin:_handleEndOfBook(ui, show_native)
    local _ = i18n._
    local T = i18n.T
    if self.is_active and self.current_book_id then
        local ok, handled, reason = pcall(self.sync.promptNextChapter, self.sync, ui, show_native)
        if ok and handled then
            self.last_end_of_chapter = "handled"
            return true
        end
        if not ok then
            self.last_end_of_chapter = "error: " .. tostring(handled)
            logger.warn("kouchiyomi: end-of-chapter handler failed:", tostring(handled))
            self:notify(T(_("End-of-chapter handling failed: %1"), tostring(handled)), "error")
        else
            self.last_end_of_chapter = "declined: " .. tostring(reason)
        end
        return false
    elseif self.is_active and self.api and self.sync:isUnderDownloadDir(ui.document and ui.document.file) then
        self.last_end_of_chapter = "not linked"
        local ButtonDialog = require("ui/widget/buttondialog")
        local dialog
        dialog = ButtonDialog:new{
            title = _("This chapter is not linked to Uchiyomi, so it cannot be marked read there or followed by the next chapter.")
                .. (self.autolink_failure and ("\n(" .. self.autolink_failure .. ")") or ""),
            buttons = {
                { { text = _("Link it now..."), is_enter_default = true,
                    callback = function() UIManager:close(dialog); self.sync:matchCurrentBook() end } },
                { { text = _("Default action"), callback = function() UIManager:close(dialog); show_native() end },
                  { text = _("Cancel"), callback = function() UIManager:close(dialog) end } },
            },
        }
        UIManager:show(dialog)
        return true
    end
    self.last_end_of_chapter = self.is_active and "not a Uchiyomi chapter" or "plugin inactive"
    return false
end

--- Second line of defence: the EndOfBook event also reaches us as a reader
-- module, after the status module. If our wrapper above never ran (another
-- plugin replaced the handler after us, or a KOReader change), handle it
-- here and take KOReader's own dialog down from under ours.
function Plugin:onEndOfBook()
    if self._eob_fell_through ~= nil then
        -- our wrapper ran for this event (it either handled it, in which case
        -- the event would not have reached us, or deliberately fell through)
        self._eob_fell_through = nil
        return
    end
    if not self.is_active then return end
    self.last_end_of_chapter = "wrapper bypassed; handled by fallback"
    logger.warn("kouchiyomi: end-of-book wrapper was bypassed, using the fallback path")
    local top = UIManager:getTopmostVisibleWidget()
    local native = top and top.name == "end_document" and top or nil
    local handled = self:_handleEndOfBook(self.ui, function() end)
    if handled and native then UIManager:close(native) end
    return handled or nil
end

function Plugin:_push(from_turn)
    if not from_turn and Plugin._turn_push then
        -- Closing or sleeping with a turn's push still waiting: this push is that one.
        UIManager:unschedule(Plugin._turn_push)
        Plugin._turn_push = nil
    end
    if not self.is_active or not self.current_book_id or not self.ui or not self.ui.document then return end
    if not Sync.movedSinceBaseline(self) then return end
    self.sync:pushProgressForDocument(self.ui, from_turn)
end

function Plugin:onPageUpdate(page)
    if not self.current_book_id or type(page) ~= "number" then return end
    -- Before the progress push, and inside this same event dispatch, so the
    -- rotation's full refresh is the one this page turn was going to cost.
    pcall(Rotation.forPage, self, page)
    local interval = tonumber(self.settings.push_interval) or 5
    if self.last_pushed_page and math.abs(page - self.last_pushed_page) < interval then return end
    self.last_pushed_page = page
    -- After the page is on screen, not inside the turn: UIManager repaints once this event returns, so a push
    -- here held the new page back for the whole request (up to the timeout on a weak link). Turning on within the
    -- two seconds folds into one push, as the stream viewer does.
    if Plugin._turn_push then UIManager:unschedule(Plugin._turn_push) end
    Plugin._turn_push = function()
        Plugin._turn_push = nil
        if not self.is_active then return end
        self:_push(true)
    end
    UIManager:scheduleIn(2, Plugin._turn_push)
end

function Plugin:onCloseDocument()
    require("uchi/bookorbit_widget").markStale()
    pcall(Rotation.restore, self)
    pcall(SleepScreen.disarm, self)
    -- Before the next document's instance exists, so a delayed flush from this
    -- one cannot write its copy of the table over the new one's.
    self:flushSettings()
    self:_push()
    -- Chapter just read is hist[1]; fold the series' older entries into it.
    pcall(require("uchi/history").collapse, self)
    self:_removeFooterIndicator()
    if self.current_book_id and self.ui then
        pcall(function() self.bookmarks:syncOpenDocument(self.ui, false) end)
    end
    self.is_active = false
    self.current_book_id = nil
end

function Plugin:onSuspend()
    self:_push()
    self:flushSettings()
end

function Plugin:onAnnotationsModified(items)
    if not self.current_book_id or not self.ui then return end
    pcall(function() self.bookmarks:onAnnotationsModified(self.ui, items) end)
end

--- Run catch-up steps one per timer, a few seconds apart, in the API's fast mode (short timeouts; the
-- first failure skips the rest). Each step is its own tick so the UI repaints between them, and a slow
-- or absent network costs seconds, not the sum of every request's timeout.
function Plugin:runBackground(steps, on_done)
    local i = 0
    local function nxt()
        i = i + 1
        local step = steps[i]
        if not step then
            if self.api then self.api.fast, self.api.fast_dead = false, false end
            if on_done then on_done() end
            return
        end
        if self.api then
            self.api.fast = true
            pcall(step)
            self.api.fast = false
        end
        UIManager:scheduleIn(3, nxt)
    end
    if self.api then self.api.fast_dead = false end
    UIManager:scheduleIn(10, nxt)
end

function Plugin:onNetworkConnected()
    if not self.api then return end
    if Plugin._connect_pending then return end
    Plugin._connect_pending = true
    local steps = {
        function()
            if next(self.settings.offline_progress_buffer or {}) then self.sync:flushOfflineProgress(false) end
        end,
        function() self.bookmarks:flushOffline() end,
        function() require("uchi/bookorbit_widget").refresh() end,
        function()
            if self.is_active and self.current_book_id and self.ui and self.ui.document then
                -- The series first: a chapter opened offline asks nothing until now, and
                -- on its own the page-level pull only offers the end of this chapter.
                self.sync:syncOnOpen(self.ui)
                self.bookmarks:syncOpenDocument(self.ui, false)
            end
        end,
        function() self.sync:processCleanup() end,
        function()
            if self.is_active and self.current_book_id then
                self.sync:readAhead(self.current_book_id, self.settings.read_ahead)
            end
        end,
        function()
            -- Off by default; at most every 6 hours when on.
            if self.settings.reconcile_on_connect == true
                and os.time() - (tonumber(self.settings.reconcile_last) or 0) > 6 * 3600 then
                self.settings.reconcile_last = os.time()
                self:saveSettings()
                self.sync:reconcileDownloaded(false)
            end
        end,
    }
    self:runBackground(steps, function() Plugin._connect_pending = nil end)
end

return Plugin
