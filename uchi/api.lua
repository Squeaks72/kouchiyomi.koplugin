--[[
    Uchiyomi API connector for KOReader.

    One credential does almost everything: a long-lived Uchiyomi API token
    ("uy_...") sent as `Authorization: Bearer`. It is accepted by the native
    /api/* routes, by the Komga-compatible /api/v1/* routes (thumbnails, page
    images) and by /img/*.

    The only exception is whole-chapter CBZ download, which Uchiyomi serves
    over OPDS (/opds/book/{id}/file) behind HTTP Basic auth with the account
    username and a separate OPDS token. When no OPDS token is configured the
    plugin falls back to fetching the pages one by one and building a CBZ
    locally (core/zip.lua).
--]]

local Whole = require("uchi/wholenum")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local url_utils = require("socket.url")
local logger = require("logger")
local JSON = require("json")

local function encode_base64(data)
    local b = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    return ((data:gsub(".", function(x)
        local r, byte = "", x:byte()
        for i = 8, 1, -1 do r = r .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and "1" or "0") end
        return r
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
        if #x < 6 then return "" end
        local c = 0
        for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
        return b:sub(c + 1, c + 1)
    end) .. ({ "", "==", "=" })[#data % 3 + 1])
end

local UchiyomiAPI = {}
UchiyomiAPI.__index = UchiyomiAPI

-- Uchiyomi API token names start with this prefix; we use it to tell an API
-- token from a short-lived session JWT when validating settings.
UchiyomiAPI.TOKEN_PREFIX = "uy_"

local function perform_request(args)
    local response_body = {}
    local request_params = {
        url = args.url,
        method = args.method or "GET",
        headers = args.headers or {},
        sink = args.sink or ltn12.sink.table(response_body),
        timeout = args.timeout or 15,
        redirect = false,
    }
    if args.post_data then
        request_params.source = ltn12.source.string(args.post_data)
        request_params.headers["Content-Length"] = tostring(#args.post_data)
    end
    -- KOReader's socket stack honours a global timeout; set it for slow links.
    local ok_su, socketutil = pcall(require, "socketutil")
    if ok_su and socketutil and socketutil.set_timeout then
        local block = args.timeout or 15
        local total = args.total_timeout or math.max(60, block * 4)
        pcall(socketutil.set_timeout, socketutil, block, total)
    end

    local res, code, headers, status
    if args.url:find("https://") == 1 then
        res, code, headers, status = https.request(request_params)
    else
        res, code, headers, status = http.request(request_params)
    end
    if ok_su and socketutil and socketutil.reset_timeout then
        pcall(socketutil.reset_timeout, socketutil)
    end

    logger.dbg("kouchiyomi API", request_params.method, args.url, "->", tostring(code))
    if not res then
        logger.warn("kouchiyomi API request failed:", tostring(code), args.url)
        return nil, code or "Network request failed"
    end
    return {
        code = tonumber(code) or code,
        body = not args.sink and table.concat(response_body) or nil,
        headers = headers,
        status = status,
    }
end

local function escape(str)
    return url_utils.escape(tostring(str))
end

--- Create a connector.
-- opts = { api_token=, username=, opds_token=, show_adult=, reveal_all=, session_token= }
function UchiyomiAPI:new(base_url, opts)
    local o = setmetatable({}, self)
    opts = opts or {}
    if type(base_url) == "string" then
        o.base_url = base_url:gsub("/+$", "")
    else
        o.base_url = ""
    end
    o.api_token = opts.api_token
    o.session_token = opts.session_token
    o.username = opts.username
    o.opds_token = opts.opds_token
    o.show_adult = opts.show_adult and true or false
    o.reveal_all = opts.reveal_all and true or false
    o.settings = opts.settings
    return o
end

function UchiyomiAPI:isConfigured()
    return self.base_url ~= "" and ((self.api_token and self.api_token ~= "") or (self.session_token and self.session_token ~= ""))
end

function UchiyomiAPI:hasOpds()
    return self.username and self.username ~= "" and self.opds_token and self.opds_token ~= ""
end

function UchiyomiAPI:get_headers(accept)
    local headers = {
        ["Accept"] = accept or "application/json",
        ["Content-Type"] = "application/json",
        ["User-Agent"] = "kouchiyomi/KOReader",
    }
    local tok = (self.api_token and self.api_token ~= "") and self.api_token or self.session_token
    if tok and tok ~= "" then
        headers["Authorization"] = "Bearer " .. tok
    end
    return headers
end

-- Append ?adult=1 (or &adult=1) when the user opted in to 18+ libraries.
--[[
    Ask to be shown 18+ on this request.

    Only for a listing the reader has deliberately gone looking in -- the series
    of a library that is itself 18+. Uchiyomi's `browsable()` hides 18+ from
    every listing that does not carry this, and its `visible()` (by-id lookups,
    pages, the chapter list, next/previous, progress) never filters at all, so a
    chapter opened by id reads normally whether or not this was ever sent. That
    is the whole of the plugin's 18+ hiding: it does not ask, so the home rails,
    updates, favourites, history and bookmarks come back without them.

    Carried as a query parameter because that is what the server reads (a header
    would collide with its service worker's URL-keyed cache -- see
    `hideAdultLibraries` in bff/src/lib/visibility.ts).
--]]
function UchiyomiAPI:withAdult(path)
    if not self.show_adult then return path end
    if path:find("%?") then return path .. "&adult=1" end
    return path .. "?adult=1"
end

--[[
    A listing that follows the "Show 18+" setting (`reveal_all`), the way Uchiyomi's own switch does: with it on the
    request carries `adult=1` and the server includes 18+ in search, the home rails, updates, favourites, history,
    collections and bookmarks. Off (the default) it is the path untouched, and none of those ever list 18+.
    How an 18+ chapter is read (streamed or downloaded) is the ordinary open mode, like any other chapter.
--]]
function UchiyomiAPI:listing(path)
    if not self.reveal_all or path:find("adult=1", 1, true) then return path end
    return (path:find("%?") and (path .. "&adult=1")) or (path .. "?adult=1")
end

--- JSON request. Returns decoded table (or true for empty 2xx), else nil, err, code.
function UchiyomiAPI:request(path, method, body, opts)
    opts = opts or {}
    local url = self.base_url .. path
    local post_data = body and JSON.encode(body) or nil
    local headers = self:get_headers()
    -- One call on another credential (an admin session for the few admin-only actions); nothing is stored.
    if opts.token then headers["Authorization"] = "Bearer " .. opts.token end
    -- Uchiyomi rejects an empty body when a JSON content type is declared.
    if not post_data then headers["Content-Type"] = nil end
    -- Background catch-up work (see Plugin:runBackground) runs in "fast" mode: short timeouts, and after
    -- the first network failure the rest of that batch is skipped instead of each waiting out its own.
    if self.fast and self.fast_dead then return nil, "skipped: network not answering" end
    local res, err = perform_request({
        url = url,
        method = method or "GET",
        headers = headers,
        post_data = post_data,
        -- A JSON call to this server answers in milliseconds on a working
        -- link, so the only thing a long timeout buys is a longer freeze: these
        -- run synchronously on the UI thread, and a minute of it is
        -- indistinguishable from a crash. File and page downloads pass their
        -- own, much longer, timeouts (download_book, download_page).
        timeout = opts.timeout or (self.fast and 4 or 10),
        total_timeout = opts.total_timeout or (self.fast and 8 or 25),
    })
    if not res then
        if self.fast then self.fast_dead = true end
        return nil, err
    end
    if res.code < 200 or res.code >= 300 then
        local msg = "Server returned status " .. tostring(res.code)
        if res.body and res.body ~= "" then
            local ok, parsed = pcall(JSON.decode, res.body)
            if ok and type(parsed) == "table" then
                if parsed.message then msg = tostring(parsed.message)
                elseif parsed.error then msg = tostring(parsed.error) end
            end
        end
        logger.warn("kouchiyomi API bad status", tostring(res.code), url, msg)
        return nil, msg, res.code
    end
    if res.code == 204 or not res.body or res.body == "" then return true end
    local ok, parsed = pcall(JSON.decode, res.body)
    if not ok then
        return nil, "JSON parsing failed: " .. tostring(parsed)
    end
    -- The response headers ride along as a fourth value for the few callers that read one.
    return parsed, nil, nil, res.headers
end

--- Binary GET (images, files). Returns body string, or nil, err.
function UchiyomiAPI:request_raw(path, opts)
    opts = opts or {}
    local url = path:find("^https?://") and path or (self.base_url .. path)
    local headers = self:get_headers(opts.accept or "*/*")
    headers["Content-Type"] = nil
    local sink, file
    if opts.dest_path then
        local err
        file, err = io.open(opts.dest_path, "wb")
        if not file then return nil, "Failed to open file for writing: " .. tostring(err) end
        sink = ltn12.sink.file(file)
    end
    local res, err = perform_request({
        url = url,
        method = "GET",
        headers = headers,
        sink = sink,
        timeout = opts.timeout or 30,
        total_timeout = opts.total_timeout,
    })
    if file then pcall(file.close, file) end
    if not res then
        if opts.dest_path then os.remove(opts.dest_path) end
        return nil, err
    end
    if res.code < 200 or res.code >= 300 then
        if opts.dest_path then os.remove(opts.dest_path) end
        return nil, "Server error " .. tostring(res.code), res.code
    end
    return opts.dest_path and true or res.body
end

-- ---------------------------------------------------------------------------
-- Auth / setup
-- ---------------------------------------------------------------------------

--- Log in with username/password (+ optional TOTP). Stores a session token
-- on this connector so create_api_token() can be called next.
function UchiyomiAPI:login(username, password, totp)
    local saved = self.api_token
    self.api_token = nil
    local body = { username = username, password = password }
    if totp and totp ~= "" then
        -- The server reads the one-time code from `code` (its OpenAPI file says
        -- `totp`; send both). Spaces people type between digit groups are dropped.
        local clean = tostring(totp):gsub("%s+", "")
        body.code = clean
        body.totp = clean
    end
    local res, err, code = self:request("/auth/login", "POST", body)
    self.api_token = saved
    if not res or type(res) ~= "table" or not res.accessToken then
        if code == 429 then err = "Too many login attempts, wait a few minutes"
        elseif err == "totp_required" then err = "This account has 2FA enabled: enter the current 6-digit code"
        elseif err == "totp_invalid" or err == "Incorrect authentication code." then err = "The 2FA code was rejected; codes expire every 30 seconds, try a fresh one"
        elseif err == "invalid_credentials" then err = "Wrong username or password"
        elseif code == 423 then err = "Account temporarily locked after too many failed attempts; wait 15 minutes"
        end
        return nil, err or "Login failed"
    end
    self.session_token = res.accessToken
    self.username = username
    return res
end

--- Mint a long-lived API token (needs a session or API token). Returns the
-- secret string.
function UchiyomiAPI:create_api_token(name, show_adult, expires_in_days)
    local body = { name = name, scopes = { "read", "write" }, showAdult = show_adult and true or false }
    if expires_in_days then body.expiresInDays = expires_in_days end
    local res, err = self:request("/api/tokens", "POST", body)
    if not res or type(res) ~= "table" or not res.token then
        return nil, err or "Token creation failed"
    end
    return res.token, res.id
end

--- Log in for ONE admin action: the session token is returned and kept nowhere on this connector, so the token
-- the device normally runs on (read + write, which the server's admin routes refuse) is untouched.
function UchiyomiAPI:admin_login(username, password, totp)
    local saved_token, saved_session, saved_user = self.api_token, self.session_token, self.username
    local res, err = self:login(username, password, totp)
    self.api_token, self.session_token, self.username = saved_token, saved_session, saved_user
    if not res then return nil, err end
    return res.accessToken
end

function UchiyomiAPI:get_opds_token_status()
    return self:request("/api/opds/token")
end

--- Issue (or rotate!) the account's OPDS token. Returns the secret.
function UchiyomiAPI:create_opds_token()
    local res, err = self:request("/api/opds/token", "POST")
    if not res or type(res) ~= "table" or not res.token then
        return nil, err or "OPDS token creation failed"
    end
    return res.token
end

function UchiyomiAPI:ping()
    local me, err = self:request("/auth/me")
    if not me then return false, err end
    if type(me) == "table" and me.username then self.username = me.username end
    return true, me
end

--- A random series to read (uchi/shuffle). `p`: within, after, library, exclude, without (all strings), adult (true).
function UchiyomiAPI:shuffle(p)
    local parts = {}
    for _i, key in ipairs({ "within", "after", "library", "exclude", "without" }) do
        if p[key] then
            -- The ids are plain tokens; only the commas between them need no escaping either.
            local value = tostring(p[key]):gsub("[^%w_%-%.,]", function(c) return string.format("%%%02X", c:byte()) end)
            parts[#parts + 1] = key .. "=" .. value
        end
    end
    if p.adult then parts[#parts + 1] = "adult=1" end
    local path = "/api/shuffle" .. (#parts > 0 and ("?" .. table.concat(parts, "&")) or "")
    return self:request(self:listing(path))
end

-- ---------------------------------------------------------------------------
-- Library browsing
-- ---------------------------------------------------------------------------

function UchiyomiAPI:get_libraries()
    return self:request("/api/libraries")
end

--- Paged series search.
-- condition follows Uchiyomi's (Komga-like) predicate form, e.g.
--   { libraryId = { operator = "is", value = "lib" } }
--   { readStatus = { operator = "is", value = "IN_PROGRESS" } }
-- sort is "field,dir" with field in updated|added|title|author|unread|favorites|random.
--- `reveal` asks for 18+ to be included, and is only ever true for a listing
-- the reader went looking in (the series of a library flagged 18+). Plain
-- search does not set it, so a title never turns up unasked.
function UchiyomiAPI:search_series(query, page, size, condition, sort, reveal)
    local body = { page = page or 0, size = size or 40 }
    if query and query ~= "" then body.query = query end
    if condition then body.condition = condition end
    if sort then body.sort = sort end
    local path = reveal and self:withAdult("/api/series/search") or "/api/series/search"
    path = self:listing(path)
    return self:request(path, "POST", body)
end

--[[
    Every series title in the given libraries, asking to be shown 18+ whatever
    the "let me open 18+ libraries" setting says.

    Not a listing anyone sees, and the one place that override is right: it
    exists so the statistics purge can recognise its own rows by series name,
    and a reader who has hidden 18+ from their browser has not asked to keep
    18+ rows in their reading statistics.
--]]
function UchiyomiAPI:series_titles_in(library_ids)
    local titles = {}
    for _i, lib_id in ipairs(library_ids or {}) do
        local page = 0
        while true do
            local body = {
                page = page, size = 100, sort = "title,asc",
                condition = { libraryId = { operator = "is", value = lib_id } },
            }
            local res = self:request("/api/series/search?adult=1", "POST", body)
            if type(res) ~= "table" then break end
            local content = res.content or res
            if type(content) ~= "table" or #content == 0 then break end
            for _j, series in ipairs(content) do
                local name = series.name or (series.metadata and series.metadata.title)
                if type(name) == "string" and name ~= "" then titles[name] = true end
            end
            if res.last == nil or res.last == true then break end
            page = page + 1
            if page > 200 then break end
        end
    end
    return titles
end

--- Every series id in the given libraries, 18+ included, as a set. nil, err unless all of it could be read: an answer
-- cut short would quietly bring series back.
function UchiyomiAPI:series_ids_in(library_ids)
    local ids = {}
    for _i, lib_id in ipairs(library_ids or {}) do
        local page = 0
        while true do
            local body = {
                page = page, size = 100, sort = "title,asc",
                condition = { libraryId = { operator = "is", value = lib_id } },
            }
            local res, err = self:request("/api/series/search?adult=1", "POST", body)
            if type(res) ~= "table" then return nil, err end
            local content = res.content or res
            if type(content) ~= "table" then return nil, "bad answer" end
            for _j, series in ipairs(content) do
                if series.id then ids[tostring(series.id)] = true end
            end
            if #content == 0 or res.last == nil or res.last == true then break end
            page = page + 1
            if page > 200 then return nil, "too many pages" end
        end
    end
    return ids
end

function UchiyomiAPI:get_series(series_id)
    return self:request("/api/series/" .. escape(series_id))
end

--- The series without the side effect: GET /api/series/:id marks its new chapters as seen ("+3 new" gone on every
-- device), which is right when Tim opens the series and wrong for the plugin's own bookkeeping (a download, an 18+
-- check). The Komga-compatible DTO has the title, library, age rating, summary and genres those need.
function UchiyomiAPI:get_series_quiet(series_id)
    return self:request("/api/v1/series/" .. escape(series_id))
end

--- Chapters of a series in reading order, paged. Each book carries readProgress.
function UchiyomiAPI:get_series_books(series_id, page, size, sort)
    local path = "/api/series/" .. escape(series_id) .. "/books?page=" .. tostring(page or 0) .. "&size=" .. tostring(size or 40)
    if sort then path = path .. "&sort=" .. sort end
    return self:request(path)
end

--- Every chapter of a series (loops server pages). Returns a plain array.
function UchiyomiAPI:get_all_series_books(series_id)
    local out = {}
    local page = 0
    while true do
        local res, err = self:get_series_books(series_id, page, 100)
        if not res or type(res) ~= "table" then return #out > 0 and out or nil, err end
        local content = res.content or res
        for _i, b in ipairs(content) do table.insert(out, b) end
        if res.last == nil or res.last == true or #content == 0 then break end
        page = page + 1
        if page > 200 then break end
    end
    return out
end

function UchiyomiAPI:get_book(book_id)
    return self:request("/api/books/" .. escape(book_id))
end

--- A private note on a series (optionally tied to one of its chapters). `body` is at most 4000 characters.
function UchiyomiAPI:post_note(series_id, book_id, body)
    return self:request("/api/notes", "POST", { seriesId = series_id, bookId = book_id, body = body })
end

--[[
    The page list of a chapter.

    With `opts.spreads` it asks for `?spreads=1`, which makes the server flag the first page of each pair a source cut
    from one spread (`join`). That is measured in the background the first time anyone asks, and the answer to that
    first ask is the plain list with `x-spreads: pending`. `opts.wait` is how many times to ask again, a couple of
    seconds apart (only where a pause is harmless -- a download); 0 takes the plain list. An older server ignores the
    parameter and answers the plain list.
--]]
function UchiyomiAPI:get_book_pages(book_id, opts)
    local path = "/api/books/" .. escape(book_id) .. "/pages"
    if not (opts and opts.spreads) then return self:request(path) end
    local waits = tonumber(opts.wait) or 0
    local pages, err, code, headers
    for attempt = 0, waits do
        pages, err, code, headers = self:request(path .. "?spreads=1")
        local state = headers and headers["x-spreads"]
        if not pages or state ~= "pending" then break end
        if attempt < waits then
            local ok_s, socket = pcall(require, "socket")
            if ok_s and socket.sleep then socket.sleep(2) end
        end
    end
    return pages, err, code
end

--- The chapter after this one, or nil (404) when it is the last.
function UchiyomiAPI:get_next_book(book_id)
    local at = book_id
    -- With "whole chapters only" a fractional answer is asked past; the cap is a guard against a loop, not a limit
    -- anyone meets (a run of 50 half-chapters in a row).
    for _step = 1, 50 do
        local res, err, code = self:request("/api/books/" .. escape(at) .. "/next")
        if not res then return nil, err, code end
        local nxt
        if type(res) == "table" and res.id then nxt = res
        elseif type(res) == "table" and type(res.next) == "table" then nxt = res.next end
        if not nxt then return nil end
        if not Whole.skips(self.settings, nxt) then return nxt end
        at = nxt.id
        if not at then return nil end
    end
    return nil
end

-- How many chapters one page of a series' chapter list holds while looking for
-- a neighbour. Big enough that most series are one request, small enough that
-- One Piece does not pull a megabyte of JSON onto a Kobo.
local SERIES_PAGE_SIZE = 100


local function chapter_number(book)
    if type(book) ~= "table" then return nil end
    local m = book.metadata or {}
    return tonumber(m.numberSort) or tonumber(m.number) or tonumber(book.number)
end

--- The entry before `book_id` in an ordered chapter list. Returns the chapter
-- (nil when `book_id` is the first one) plus whether `book_id` was in the list
-- at all, which is what tells "there is nothing before it" from "look further".
local function preceding(list, book_id, skip)
    local prev
    for _i, b in ipairs(list or {}) do
        if tostring(b.id) == tostring(book_id) then return prev, true end
        -- A tombstone is listed but has no pages behind it (lib/chapterCleanup),
        -- so it is not a chapter to go back to -- the server's own /next skips
        -- these the same way.
        if not b.pruned and not (skip and skip(b)) then prev = b end
    end
    return nil, false
end

--[[
    The chapter before this one: the counterpart of get_next_book.

    Uchiyomi has no /previous route -- the server implements it (`bookPrevious`
    in lib/ownedCatalog.ts) but nothing is routed to it, and the request 404s as
    an unknown route -- so this reads the series' own chapter list, which comes
    back in exactly the order adjacency is defined in there: chapter number
    ascending, then file name.

    Returns the chapter, or nil when this is the first chapter of the series,
    or nil plus an error when the question could not be answered.
--]]
function UchiyomiAPI:get_previous_book(book_id)
    local book, berr, bcode = self:get_book(book_id)
    if type(book) ~= "table" or not book.seriesId then
        return nil, berr or "chapter not found", bcode
    end
    local series_id = book.seriesId
    local number = chapter_number(book)
    local function skip(b) return Whole.skips(self.settings, b) end

    local pages = {}
    local function fetch(p)
        if p < 0 then return nil end
        if pages[p] ~= nil then return pages[p] end
        local res, err, code = self:get_series_books(series_id, p, SERIES_PAGE_SIZE)
        if type(res) ~= "table" then return nil, err, code end
        local content = res.content or res
        pages[p] = content
        return content, nil, nil, res
    end

    local first, ferr, fcode, meta = fetch(0)
    if not first then return nil, ferr or "no chapter list", fcode end
    local total_pages = tonumber(meta and meta.totalPages) or 1

    -- Which page of the list our chapter is on. The list is sorted by number, so
    -- it is the last page that does not already start past us. (One request for
    -- a series that fits on one page, four for a 1,200-chapter One Piece.)
    local page = 0
    if total_pages > 1 and number then
        local lo, hi = 0, total_pages - 1
        while lo < hi do
            local mid = math.ceil((lo + hi) / 2)
            local content = fetch(mid)
            if not content or #content == 0 then break end
            local n = chapter_number(content[1])
            if n and n <= number then lo = mid else hi = mid - 1 end
        end
        page = lo
    end

    -- The page before it too: our chapter may be the first entry on its page,
    -- and then the answer is the last entry of the one before.
    local window = {}
    for _i, b in ipairs(fetch(page - 1) or {}) do table.insert(window, b) end
    for _i, b in ipairs(fetch(page) or {}) do table.insert(window, b) end
    local prev, found = preceding(window, book_id, skip)
    if found then return prev end

    -- Not where the numbers said it would be: two files can share a chapter
    -- number (the " (2)" copies in this library do), and the tie is broken by a
    -- file name we do not have here. Rare and worth one slow walk of the series.
    local all = self:get_all_series_books(series_id)
    if type(all) ~= "table" then return nil, "chapter not found in its series" end
    prev, found = preceding(all, book_id, skip)
    if not found then return nil, "chapter not found in its series" end
    return prev
end

function UchiyomiAPI:get_read_progress(book_id)
    local book, err = self:get_book(book_id)
    if not book then return nil, err end
    return book.readProgress or false, nil, book
end

--[[
    Where the reader is in a whole series, not in one chapter: the furthest
    chapter they have any progress on, at the page they left it on -- or the
    chapter after it when that one is finished. The returned book carries its
    own readProgress, so the page comes with it.

    Read from the series' own chapter list, newest chapter first, and not from
    /api/history. History is ordered by the last write, and this device writes
    too: a Kobo left on chapter 230 that is told to jump to its last page records
    230 as the newest event, so "the newest row" then names the chapter it is
    already in, however far the phone has got. It also holds only the last 200
    chapters across every series, and hides 18+ unless asked. The list has none
    of those problems.

    Pass `current` (the open chapter) to stop at it: what is further back is not
    somewhere to catch up to, and a reader far behind the newest chapter would
    otherwise pull the whole list.

    Having finished the last chapter there is, the position is that chapter:
    nothing comes after it, but it can still be well ahead of this device.

    Returns the book plus how it was chosen, or nil plus a reason.
--]]
function UchiyomiAPI:get_series_position(series_id, current)
    if not series_id then return nil, "no series" end
    local floor = chapter_number(current)
    -- The chapter above the one being looked at. A tombstone is listed but has
    -- no pages behind it (lib/chapterCleanup), so it is never somewhere to land.
    local above
    local page = 0
    while true do
        local res, err = self:get_series_books(series_id, page, SERIES_PAGE_SIZE, "metadata.numberSort,desc")
        if type(res) ~= "table" then return nil, err or "no chapter list" end
        local content = res.content or res
        for _i, b in ipairs(content) do
            local n = chapter_number(b)
            if floor and n and n < floor then return nil, "nothing ahead" end
            local rp = b.readProgress
            if Whole.skips(self.settings, b) then
                -- passed over: neither where the reader is nor somewhere to land
            elseif type(rp) == "table" and (rp.completed or (tonumber(rp.page) or 0) > 0) then
                if not rp.completed and not b.pruned then return b, "furthest" end
                if above then return above, "next after furthest" end
                if b.pruned then return nil, "series finished" end
                return b, "series finished"
            end
            if not b.pruned and not Whole.skips(self.settings, b) then above = b end
        end
        if res.last == nil or res.last == true or #content == 0 then break end
        page = page + 1
    end
    return nil, "not read yet"
end

--- Is `book` a later chapter of its series than `other`? nil when the numbers
-- cannot say: missing on either side, or the same number on two files (this
-- library has " (2)" copies, and only the file name tells those apart).
function UchiyomiAPI.chapter_is_after(book, other)
    local a, b = chapter_number(book), chapter_number(other)
    if not a or not b or a == b then return nil end
    return a > b
end

--- Record progress. silent=true writes exactly what is given (may move
-- backwards) without touching history; otherwise the server only moves forward.
-- `at_ms` says when the event really happened (client ms) -- for a replay out of the offline buffer, which the server
-- would otherwise take for "now" and let a stale page overwrite where the reader has since got to.
function UchiyomiAPI:put_progress(book_id, page, completed, silent, at_ms)
    local body = { page = page, completed = completed and true or false }
    if silent then body.silent = true end
    if at_ms then body.at = math.floor(at_ms) end
    return self:request("/api/books/" .. escape(book_id) .. "/progress", "PUT", body)
end

function UchiyomiAPI:get_history(limit)
    return self:request(self:listing("/api/history?limit=" .. tostring(limit or 50)))
end

--- Favourited series with unseen new chapters: { content = { { series=, newCount=, latestAt= } } }
function UchiyomiAPI:get_updates()
    return self:request(self:listing("/api/updates"))
end

--- The home screen: { onDeck = { book... }, updated = { series... }, new = { series... } }.
-- onDeck is Uchiyomi's "Keep reading" rail: per recently read series, the
-- chapter you are part-way through or, if you finished it, the next unread one.
function UchiyomiAPI:get_home()
    return self:request(self:listing("/api/home"))
end

--- When, and on which device, `book_id` was last read: { at = epoch seconds, device = name } with either part nil.
-- For the progress sheet's "Uchiyomi" line ("Ch. 17, page 3 of 22, Pixel 8, 2 h ago"). /api/home's onDeck rows carry
-- `lastDevice` { name, at } (only for events that named a device, which the Kobo's own pushes do not), and
-- /api/history rows carry `created_at` for everything else. Both are listings, so an 18+ chapter is in neither and
-- comes back empty: the sheet just leaves the words out. Best effort, never an error.
function UchiyomiAPI:get_position_seen(book_id)
    if not book_id then return {} end
    local id = tostring(book_id)
    local home = self:get_home()
    if type(home) == "table" and type(home.onDeck) == "table" then
        for _i, b in ipairs(home.onDeck) do
            if tostring(b.id) == id and type(b.lastDevice) == "table" then
                return { at = UchiyomiAPI.parse_iso(b.lastDevice.at), device = b.lastDevice.name }
            end
        end
    end
    local hist = self:get_history(50)
    local rows = type(hist) == "table" and (hist.content or hist) or {}
    for _i, r in ipairs(rows) do
        if type(r) == "table" and tostring(r.book_id) == id then return { at = UchiyomiAPI.parse_iso(r.created_at) } end
    end
    return {}
end

--- "2026-11-22T10:15:30.123Z" (UTC, as the server writes it) to epoch seconds, or nil.
function UchiyomiAPI.parse_iso(s)
    if type(s) ~= "string" then return nil end
    local y, mo, d, h, mi, sec = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
    if not y then return nil end
    local t = os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(sec), isdst = false }
    if not t then return nil end
    -- os.time read those fields as local time; shift by this zone's offset from UTC.
    local now = os.time()
    local utc = os.date("!*t", now)
    utc.isdst = false
    return t + (now - os.time(utc))
end

--- The caller's own lists: { content = { { id=, name=, item_count= } } }. The built-in "favorites" list
-- is not among them, but answers to the same id below.
function UchiyomiAPI:get_collections()
    return self:request(self:listing("/api/collections"))
end

--- One list with its series in the list's own order: { id=, name=, items = { series... } }.
-- `reveal` asks for 18+ as well (see withAdult), for a list read on behalf of an 18+ library the reader opened.
function UchiyomiAPI:get_collection(id, reveal)
    local path = "/api/collections/" .. escape(id)
    return self:request(self:listing(reveal and self:withAdult(path) or path))
end

function UchiyomiAPI:get_favorites(reveal)
    return self:request(self:listing(reveal and self:withAdult("/api/favorites") or "/api/favorites"))
end

function UchiyomiAPI:add_favorite(series_id)
    return self:request("/api/favorites", "POST", { seriesId = series_id })
end

function UchiyomiAPI:remove_favorite(series_id)
    return self:request("/api/favorites/" .. escape(series_id), "DELETE")
end

--- Mark every chapter of some series read or unread in one request (no reading statistics are written).
function UchiyomiAPI:set_series_read(series_ids, completed)
    return self:request("/api/library/bulk/read", "POST", { seriesIds = series_ids, completed = completed and true or false }, { timeout = 30, total_timeout = 60 })
end

--- The caller's own (manual) lists: { content = { { id=, name=, ... } } }.
function UchiyomiAPI:get_lists()
    return self:request(self:listing("/api/collections"))
end

function UchiyomiAPI:create_list(name)
    return self:request("/api/collections", "POST", { name = name })
end

function UchiyomiAPI:add_to_list(list_id, series_id)
    return self:request("/api/collections/" .. escape(list_id) .. "/items", "POST", { seriesId = series_id })
end

-- Admin-only actions. The server refuses them on a read + write token, so each takes `token` (an admin session
-- from admin_login) and sends it for that one call; nil uses the device's own token.

--- "Remove from library": hides the series. Files, progress and favourites stay; Admin > Library puts it back.
function UchiyomiAPI:admin_hide_series(series_id, token)
    return self:request("/api/admin/series/" .. escape(series_id), "DELETE", nil, { token = token })
end

--- Start "check for new chapters" for one series (the server runs it in the background).
function UchiyomiAPI:admin_check_series(series_id, token)
    return self:request("/api/admin/series/" .. escape(series_id) .. "/check", "POST", nil, { token = token })
end

--- Monitor (auto-update) or stop monitoring a series.
function UchiyomiAPI:admin_set_monitored(series_id, monitored, token)
    return self:request("/api/admin/series/bulk/auto-update", "POST",
        { seriesIds = { series_id }, autoUpdate = monitored and true or false }, { token = token })
end

--- All of the caller's page bookmarks:
-- { content = { { book_id=, series_id=, page=, note=, created_at=, book_title=, number=, series_title= } } }
-- The listing is capped at 500 rows (newest first) and hides 18+ unless adult=1, so it is not "every bookmark";
-- with a series id it is that series' marks, asked for by id, so 18+ is included (adult=1, nothing is displayed).
function UchiyomiAPI:get_bookmarks(series_id)
    if series_id and series_id ~= "" then
        return self:request("/api/bookmarks?adult=1&seriesId=" .. escape(series_id))
    end
    return self:request(self:listing("/api/bookmarks"))
end
UchiyomiAPI.BOOKMARKS_CAP = 500

function UchiyomiAPI:add_bookmark(book_id, page)
    return self:request("/api/bookmarks/" .. escape(book_id) .. "/" .. tostring(page), "PUT")
end

function UchiyomiAPI:remove_bookmark(book_id, page)
    return self:request("/api/bookmarks/" .. escape(book_id) .. "/" .. tostring(page), "DELETE")
end

-- ---------------------------------------------------------------------------
-- Images & files
-- ---------------------------------------------------------------------------

function UchiyomiAPI:download_series_thumbnail(series_id)
    return self:request_raw("/api/v1/series/" .. escape(series_id) .. "/thumbnail", { accept = "image/*" })
end

function UchiyomiAPI:download_book_thumbnail(book_id)
    return self:request_raw("/api/v1/books/" .. escape(book_id) .. "/thumbnail", { accept = "image/*" })
end

--- KOReader cannot decode AVIF, in a CBZ ("No reader engine for this file") or streamed. An AVIF file names its
-- type at byte 5: ftypavif for a still, ftypavis for a sequence.
local function is_avif(bytes)
    if type(bytes) ~= "string" then return false end
    local brand = bytes:sub(5, 12)
    return brand == "ftypavif" or brand == "ftypavis"
end

--- One page image (1-based). Returns bytes, always in a format KOReader can show: an AVIF page is asked for again
-- from the route that re-encodes it (`w` is the server's largest, and it never enlarges), which answers WebP or JPEG.
function UchiyomiAPI:download_page(book_id, n)
    local bytes, err, code = self:request_raw("/api/v1/books/" .. escape(book_id) .. "/pages/" .. tostring(n), { accept = "image/*", timeout = 30 })
    if not is_avif(bytes) then return bytes, err, code end
    return self:request_raw("/img/lib/books/" .. escape(book_id) .. "/page/" .. tostring(n) .. "?w=2000", { accept = "image/*", timeout = 30 })
end

--- Page n and the one after it as a single wide image: a spread the source cut in two. The server has no route for
-- this (its reader joins the pair on screen), so both pages are fetched and stitched here (uchi/spreads).
-- `dir` is the page list's `join`. Returns bytes, extension.
function UchiyomiAPI:download_spread(book_id, n, dir)
    local first = self:download_page(book_id, n)
    local second = first and self:download_page(book_id, n + 1)
    if not (type(first) == "string" and type(second) == "string") then return nil, "page unavailable" end
    local ok, bytes, ext = pcall(require("uchi/spreads").stitch, first, second, dir)
    if ok and bytes then return bytes, ext end
    logger.warn("kouchiyomi: could not join pages", n, "and", n + 1, tostring(ok and ext or bytes))
    return nil, "could not join"
end

--- Whether chapters should be fetched with their cut spreads joined (setting `join_split_spreads`, default on).
function UchiyomiAPI:joinsSpreads()
    return not (self.settings and self.settings.join_split_spreads == false)
end

function UchiyomiAPI:page_url(book_id, n)
    return self.base_url .. "/api/v1/books/" .. escape(book_id) .. "/pages/" .. tostring(n)
end

--- Whole chapter as CBZ via OPDS (requires username + OPDS token).
function UchiyomiAPI:download_book_opds(book_id, dest_path)
    if not self:hasOpds() then return nil, "No OPDS token configured" end
    local url = self.base_url .. "/opds/book/" .. escape(book_id) .. "/file"
    local file, ferr = io.open(dest_path, "wb")
    if not file then return nil, "Failed to open file for writing: " .. tostring(ferr) end
    local res, err = perform_request({
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = "*/*",
            ["Authorization"] = "Basic " .. encode_base64(self.username .. ":" .. self.opds_token),
            ["User-Agent"] = "kouchiyomi/KOReader",
        },
        -- ltn12's file sink closes the file itself at the end; keep it open so it can be synced first.
        sink = function(chunk, serr)
            if chunk then
                local ok_w, werr = file:write(chunk)
                if not ok_w then return nil, "write failed (storage full?): " .. tostring(werr) end
            end
            return 1
        end,
        timeout = 60,
        total_timeout = 900,
    })
    require("uchi/zip").sync_file(file)
    pcall(file.close, file)
    if not res then os.remove(dest_path); return nil, err end
    if res.code < 200 or res.code >= 300 then
        os.remove(dest_path)
        return nil, "Server error " .. tostring(res.code), res.code
    end
    return true
end

--- Download a chapter to dest_path. Uses OPDS when configured, otherwise
-- assembles a CBZ from the individual pages. progress_cb(done, total) optional.
-- opts.no_join: take the server's file as it is, even when a spread is cut in two (the chapter-rescue dialog offers
-- it, uchi/openguard, for a chapter whose assembled copy would not open).
function UchiyomiAPI:download_book(book_id, dest_path, progress_cb, opts)
    opts = opts or {}
    -- A chapter with a spread the source cut in two cannot be the file the server holds: the pair has to become one
    -- wide image for KOReader to turn the screen for it. That is rare, so only those are assembled page by page; the
    -- page list is the server's own answer, and a failure to get it leaves the ordinary download to do its job.
    local listed, joins
    if self:joinsSpreads() and not opts.no_join then
        listed = self:get_book_pages(book_id, { spreads = true, wait = 2 })
        local Spreads = require("uchi/spreads")
        local set, count = Spreads.joins(listed)
        if count > 0 then joins = set end
    else
        listed = self:get_book_pages(book_id)
    end
    -- The file the server holds is no use with AVIF pages in it: those are assembled too, and download_page re-encodes them.
    local has_avif = false
    for _i, p in ipairs(type(listed) == "table" and listed or {}) do
        if type(p.fileName) == "string" and p.fileName:lower():match("%.avif$") then has_avif = true; break end
    end
    local Zip = require("uchi/zip")
    if self:hasOpds() and not joins and not has_avif then
        local ok, err, code = self:download_book_opds(book_id, dest_path)
        if ok then
            -- A whole chapter or nothing: a cut-off transfer or an error page saved as the file fails here, not
            -- later in KOReader with "No reader engine for this file or invalid file".
            local good, why = Zip.verify(dest_path)
            if good then return true end
            os.remove(dest_path)
            err = "downloaded file is damaged: " .. tostring(why)
            ok = nil
        end
        logger.warn("kouchiyomi: OPDS download failed, falling back to page assembly:", tostring(err))
        if code == 401 or code == 403 then
            -- credentials are wrong: do not hide that behind the fallback
            return nil, "OPDS token rejected (" .. tostring(code) .. "). Re-run server setup."
        end
    end
    local pages, err = listed, nil
    if type(pages) ~= "table" then pages, err = self:get_book_pages(book_id) end
    if type(pages) ~= "table" then return nil, err or "Could not list pages" end
    if #pages == 0 then return nil, "Chapter has no pages" end
    local zw, zerr = Zip.open(dest_path)
    if not zw then return nil, zerr end
    local written, i = 0, 1
    while i <= #pages do
        local p = pages[i]
        local n = p.number or i
        local bytes, perr, ext, step = nil, nil, nil, 1
        if joins and joins[n] then
            -- both pages become one image; if the join cannot be fetched the two pages go in as they are
            local joined_ext
            bytes, joined_ext = self:download_spread(book_id, n, joins[n])
            if type(bytes) == "string" and #bytes > 0 then ext, step = joined_ext or "jpg", 2 else bytes = nil end
        end
        if not bytes then
            bytes, perr = self:download_page(book_id, n)
            ext = (p.fileName and p.fileName:match("%.(%w+)$")) or "jpg"
            if ext:lower() == "avif" and bytes then ext = bytes:sub(1, 4) == "RIFF" and "webp" or "jpg" end
        end
        if not bytes then
            zw:abort()
            return nil, "Page " .. tostring(n) .. ": " .. tostring(perr)
        end
        written = written + 1
        zw:add(string.format("%04d.%s", written, ext), bytes)
        i = i + step
        if progress_cb then progress_cb(math.min(i - 1, #pages), #pages) end
    end
    local closed, cerr = zw:close()
    if not closed then return nil, cerr end
    local good, why = Zip.verify(dest_path)
    if not good then
        os.remove(dest_path)
        return nil, "assembled file is damaged: " .. tostring(why)
    end
    return true
end

return UchiyomiAPI
