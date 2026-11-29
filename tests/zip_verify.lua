-- Needs LuaJIT (uchi/zip uses the bit library): KOReader's ./luajit, or any luajit.
-- KOUCHIYOMI_DIR=/path/to/kouchiyomi.koplugin luajit tests/zip_verify.lua
local plugin_dir = os.getenv("KOUCHIYOMI_DIR") or "."
package.path = plugin_dir .. "/?.lua;" .. package.path
local Zip = require("uchi/zip")
local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end
local tmp = os.tmpname()
local function build(pages)
    local zw = assert(Zip.open(tmp))
    for i, data in ipairs(pages) do zw:add(string.format("%04d.jpg", i), data) end
    zw:add("ComicInfo.xml", "<x/>")
    assert(zw:close())
end
local function readall() local f = io.open(tmp, "rb"); local d = f:read("*a"); f:close(); return d end
local function writeall(d) local f = io.open(tmp, "wb"); f:write(d); f:close() end

build({ string.rep("a", 5000), string.rep("b", 70000), "c" })
local ok, msg, det = Zip.verify(tmp)
check("a whole archive passes", ok, msg)
check("pages counted without the xml", det.images == 3 and #det.entries == 4, det.images)
check("summary names the page count", msg:find("3 pages", 1, true), msg)

local whole = readall()
writeall(whole:sub(1, #whole - 40))
ok, msg = Zip.verify(tmp)
check("cut inside the directory fails", not ok, msg)
writeall(whole:sub(1, 40000))
ok, msg = Zip.verify(tmp)
check("cut in the middle fails and says cut short", not ok and msg:find("cut short", 1, true), msg)
writeall("")
ok, msg = Zip.verify(tmp)
check("empty file fails", not ok and msg:find("0 bytes", 1, true), msg)
writeall("<html>502 Bad Gateway</html>" .. string.rep(" ", 100))
ok, msg = Zip.verify(tmp)
check("an html error page is not a zip", not ok and msg:find("not a zip", 1, true), msg)
-- a local header overwritten in place: directory intact, data broken
local second = 30 + 8 + 5000 -- offset of the second local header
local broken = whole:sub(1, second) .. "XXXX" .. whole:sub(second + 5)
writeall(broken)
ok, msg = Zip.verify(tmp)
check("a damaged entry is named", not ok and msg:find("0002.jpg", 1, true), msg)
ok, msg = Zip.verify(tmp .. ".missing")
check("a missing file fails", not ok and msg:find("cannot open", 1, true), msg)
local zw = assert(Zip.open(tmp)); zw:add("ComicInfo.xml", "<x/>"); zw:close()
ok, msg = Zip.verify(tmp)
check("no pages fails", not ok and msg:find("no pages", 1, true), msg)
os.remove(tmp)
print(string.format("%d passed, %d failed", pass, fail))
