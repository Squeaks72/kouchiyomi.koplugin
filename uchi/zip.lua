--[[
    Minimal ZIP (store-only) writer, used to assemble a CBZ from page images
    when whole-file download over OPDS is not available.

    Pure Lua + LuaJIT bit ops. Store method (no compression) is exactly what
    image archives want anyway.
--]]

local bit = require("bit")

local Zip = {}
Zip.__index = Zip

--- Push a just-written file to the storage itself. /mnt/onboard on a Kobo is FAT: without this a chapter written
-- shortly before a freeze or reset can come back empty, its name on disk and nothing in it. Best effort: off a
-- KOReader (the plain-Lua tests) there is nothing to call, and a failure is not a reason to throw the file away.
function Zip.sync_file(f)
    pcall(function()
        f:flush()
        require("ffi/util").fsyncOpenedFile(f)
    end)
end

function Zip.sync_dir(path)
    pcall(function()
        local dir = tostring(path):match("^(.*)/[^/]+$")
        if dir then require("ffi/util").fsyncDirectory(dir) end
    end)
end

-- CRC32 (IEEE) lookup table, built lazily.
local crc_table
local function build_crc_table()
    crc_table = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if bit.band(c, 1) == 1 then
                c = bit.bxor(bit.rshift(c, 1), 0xEDB88320)
            else
                c = bit.rshift(c, 1)
            end
        end
        crc_table[i] = c
    end
end

local function crc32(data)
    if not crc_table then build_crc_table() end
    local c = 0xFFFFFFFF
    local band, bxor, rshift = bit.band, bit.bxor, bit.rshift
    local tbl = crc_table
    local sbyte = string.byte
    for i = 1, #data, 4096 do
        local j = math.min(i + 4095, #data)
        for k = i, j do
            c = bxor(tbl[band(bxor(c, sbyte(data, k)), 0xFF)], rshift(c, 8))
        end
    end
    return band(bxor(c, 0xFFFFFFFF), 0xFFFFFFFF)
end
Zip.crc32 = crc32

local function u16(n)
    n = n % 0x10000
    return string.char(n % 256, math.floor(n / 256))
end

local function u32(n)
    n = n % 0x100000000
    local b1 = n % 256; n = math.floor(n / 256)
    local b2 = n % 256; n = math.floor(n / 256)
    local b3 = n % 256; n = math.floor(n / 256)
    return string.char(b1, b2, b3, n % 256)
end

local function dos_datetime()
    local t = os.date("*t")
    local dos_time = bit.bor(bit.lshift(t.hour, 11), bit.lshift(t.min, 5), math.floor(t.sec / 2))
    local dos_date = bit.bor(bit.lshift(math.max(0, t.year - 1980), 9), bit.lshift(t.month, 5), t.day)
    return dos_time, dos_date
end

--- Open a new archive at path (written through a .part temp file).
function Zip.open(path)
    local tmp = path .. ".zippart"
    local f, err = io.open(tmp, "wb")
    if not f then return nil, "Cannot create archive: " .. tostring(err) end
    local o = setmetatable({ path = path, tmp = tmp, f = f, offset = 0, entries = {} }, Zip)
    return o
end

--- Add one stored entry.
function Zip:add(name, data)
    local crc = crc32(data)
    local size = #data
    local dtime, ddate = dos_datetime()
    local header = table.concat({
        "PK\3\4",
        u16(20),        -- version needed
        u16(0x0800),    -- flags: UTF-8 names
        u16(0),         -- method: store
        u16(dtime), u16(ddate),
        u32(crc), u32(size), u32(size),
        u16(#name), u16(0),
        name,
    })
    local ok1, e1 = self.f:write(header)
    local ok2, e2 = self.f:write(data)
    -- A full card fails here, quietly unless asked: the archive would be short, or empty, and still renamed.
    if not (ok1 and ok2) then self.write_error = self.write_error or tostring(e1 or e2) end
    table.insert(self.entries, { name = name, crc = crc, size = size, offset = self.offset, dtime = dtime, ddate = ddate })
    self.offset = self.offset + #header + size
    return true
end

--- Write the central directory and move the file into place.
function Zip:close()
    local cd_start = self.offset
    local cd_size = 0
    for _i, e in ipairs(self.entries) do
        local rec = table.concat({
            "PK\1\2",
            u16(20), u16(20),
            u16(0x0800), u16(0),
            u16(e.dtime), u16(e.ddate),
            u32(e.crc), u32(e.size), u32(e.size),
            u16(#e.name), u16(0), u16(0),
            u16(0), u16(0), u32(0),
            u32(e.offset),
            e.name,
        })
        if not self.f:write(rec) then self.write_error = self.write_error or "write failed" end
        cd_size = cd_size + #rec
    end
    if not self.f:write(table.concat({
        "PK\5\6",
        u16(0), u16(0),
        u16(#self.entries), u16(#self.entries),
        u32(cd_size), u32(cd_start),
        u16(0),
    })) then self.write_error = self.write_error or "write failed" end
    Zip.sync_file(self.f)
    self.f:close()
    if self.write_error then
        os.remove(self.tmp)
        return nil, "Could not write the archive (storage full?): " .. self.write_error
    end
    local ok, err = os.rename(self.tmp, self.path)
    if not ok then
        os.remove(self.tmp)
        return nil, "Cannot finalise archive: " .. tostring(err)
    end
    Zip.sync_dir(self.path)
    return true
end

function Zip:abort()
    pcall(function() self.f:close() end)
    os.remove(self.tmp)
end

local function rd16(s, i) local a, b = s:byte(i, i + 1); return a + b * 256 end
local function rd32(s, i) local a, b, c, d = s:byte(i, i + 3); return a + b * 256 + c * 65536 + d * 16777216 end

--[[
    Check that a CBZ is a whole zip: the end record is there, the central directory it points at is inside the file,
    and every entry it lists starts with a local header and ends inside the file. Nothing is decompressed, so this is
    a few small reads even on a Kobo. Returns ok, summary, details where details = { size, entries = {{name, size}} }.
    `ok` false means KOReader's engine would most likely refuse the file (truncated, not a zip at all, ...).
--]]
function Zip.verify(path)
    local f, err = io.open(path, "rb")
    if not f then return false, "cannot open: " .. tostring(err), { size = 0, entries = {} } end
    local size = f:seek("end") or 0
    local details = { size = size, entries = {} }
    local function done(ok, msg) f:close(); return ok, msg, details end
    if size < 22 then return done(false, "file is " .. size .. " bytes, too small to be a zip") end
    f:seek("set", 0)
    local head = f:read(4) or ""
    if head ~= "PK\3\4" and head ~= "PK\5\6" then
        local shown = head:gsub("[^%g ]", "?")
        return done(false, "not a zip (starts with '" .. shown .. "')")
    end
    local tail_len = math.min(size, 65557)
    f:seek("set", size - tail_len)
    local tail = f:read(tail_len) or ""
    local eocd
    for i = #tail - 21, 1, -1 do
        if tail:byte(i) == 0x50 and tail:sub(i, i + 3) == "PK\5\6" then eocd = i; break end
    end
    if not eocd then return done(false, "no end-of-archive record: the file is cut short (" .. size .. " bytes)") end
    local count = rd16(tail, eocd + 10)
    local cd_size, cd_start = rd32(tail, eocd + 12), rd32(tail, eocd + 16)
    details.listed = count
    if cd_start + cd_size > size then
        return done(false, string.format("central directory (%d+%d) runs past the end of the file (%d)", cd_start, cd_size, size))
    end
    f:seek("set", cd_start)
    local cd = f:read(cd_size) or ""
    local pos, problems = 1, {}
    for n = 1, count do
        if cd:sub(pos, pos + 3) ~= "PK\1\2" then
            table.insert(problems, "directory entry " .. n .. " is damaged")
            break
        end
        local csize = rd32(cd, pos + 20)
        local name_len, extra_len, comment_len = rd16(cd, pos + 28), rd16(cd, pos + 30), rd16(cd, pos + 32)
        local offset = rd32(cd, pos + 42)
        local name = cd:sub(pos + 46, pos + 45 + name_len)
        table.insert(details.entries, { name = name, size = csize })
        f:seek("set", offset)
        local lh = f:read(30) or ""
        if lh:sub(1, 4) ~= "PK\3\4" then
            table.insert(problems, name .. ": no local header at " .. offset)
        else
            local data_end = offset + 30 + rd16(lh, 27) + rd16(lh, 29) + csize
            if data_end > size then table.insert(problems, name .. ": data runs past the end of the file") end
        end
        pos = pos + 46 + name_len + extra_len + comment_len
    end
    if #problems > 0 then return done(false, table.concat(problems, "; ")) end
    local images = 0
    for _i, e in ipairs(details.entries) do
        if e.name:lower():match("%.[a-z]+$") and not e.name:lower():match("%.xml$") then images = images + 1 end
    end
    details.images = images
    if images == 0 then return done(false, "a valid zip, but it holds no pages") end
    return done(true, string.format("valid zip, %d pages, %d bytes", images, size))
end

return Zip
