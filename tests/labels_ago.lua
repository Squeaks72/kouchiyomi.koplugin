-- Labels.ago: how long ago an ISO-8601 UTC time was, in words. Run: lua5.1 tests/labels_ago.lua
package.path = "./?.lua;" .. package.path
package.preload["uchi/i18n"] = function()
    return { _ = function(s) return s end, T = function(t, a) return (t:gsub("%%1", tostring(a))) end }
end
local L = require("uchi/labels")
local fails = 0
local function check(name, ok, got) if ok then print("ok", name) else fails = fails + 1; print("FAIL", name, got) end end
local now = 1796990000
local function iso(t) return os.date("!%Y-%m-%dT%H:%M:%S.000Z", t) end
check("an hour ago is today", L.ago(iso(now - 3600), now) == "today", L.ago(iso(now - 3600), now))
check("a day ago", L.ago(iso(now - 86400 - 10), now) == "yesterday")
check("days", L.ago(iso(now - 3 * 86400), now) == "3 d ago")
check("weeks", L.ago(iso(now - 20 * 86400), now) == "2 wk ago")
check("months", L.ago(iso(now - 90 * 86400), now) == "3 mo ago")
check("in the future is today", L.ago(iso(now + 500), now) == "today")
check("a bare date", L.ago(os.date("!%Y-%m-%d", now - 5 * 86400), now) == "5 d ago")
check("nothing", L.ago(nil, now) == nil and L.ago("garbage", now) == nil)
if fails > 0 then os.exit(1) end
