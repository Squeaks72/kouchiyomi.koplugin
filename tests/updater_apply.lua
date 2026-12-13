--[[
    Installing a staged update (Updater.applyStaged), on a real folder, in plain Lua 5.1:
      lua5.1 tests/updater_apply.lua     (from the plugin folder; uses /tmp and the shell)
    The install runs at KOReader's start, before any module of the plugin is loaded, and must survive being cut short.
--]]
package.path = "./?.lua;" .. package.path
local function sh(cmd) local p = io.popen(cmd); local out = p:read("*a"); p:close(); return out end
package.preload["libs/libkoreader-lfs"] = function() return {
    attributes = function(path, key)
        local t = sh("if [ -d '" .. path .. "' ]; then echo directory; elif [ -f '" .. path .. "' ]; then echo file; fi"):gsub("%s+$", "")
        if t == "" then return nil end
        return key and t or { mode = t }
    end,
    dir = function(path)
        local names = {}
        for n in sh("ls -a '" .. path .. "'"):gmatch("[^\n]+") do table.insert(names, n) end
        local i = 0
        return function() i = i + 1; return names[i] end
    end,
    mkdir = function(path) return os.execute("mkdir -p '" .. path .. "'") == 0 end,
} end
for _i, name in ipairs{ "socket.http", "ssl.https", "ltn12", "json", "ui/uimanager", "util" } do
    package.preload[name] = function() return {} end
end
package.preload["logger"] = function() local n = function() end; return { warn = n, info = n, err = n, dbg = n } end
local Updater = require("uchi/updater")

local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end
local function write(path, text) os.execute("mkdir -p \"$(dirname '" .. path .. "')\""); local f = io.open(path, "wb"); f:write(text); f:close() end
local function read(path) local f = io.open(path, "rb"); if not f then return nil end local t = f:read("*a"); f:close(); return t end

local root = "/tmp/kouchiyomi-updater-test"
os.execute("rm -rf " .. root)
write(root .. "/main.lua", "old main")
write(root .. "/uchi/a.lua", "old a")
write(root .. "/uchi/gone.lua", "removed upstream")
write(root .. "/.update-tmp/main.lua", "new main")
write(root .. "/.update-tmp/uchi/a.lua", "new a")
write(root .. "/.update-tmp/uchi/b.lua", "new b")

check("nothing staged, nothing done", Updater.applyStaged("/tmp/kouchiyomi-nothing-here") == false)
check("no manifest yet (download incomplete): nothing installed", Updater.applyStaged(root) == false and read(root .. "/main.lua") == "old main")
write(root .. "/.update-tmp/.manifest", "main.lua\nuchi/a.lua\nuchi/b.lua\n")
check("installs", Updater.applyStaged(root) == true)
check("new files in place", read(root .. "/main.lua") == "new main" and read(root .. "/uchi/a.lua") == "new a" and read(root .. "/uchi/b.lua") == "new b")
check("old ones kept in .backup", read(root .. "/.backup/main.lua") == "old main" and read(root .. "/.backup/uchi/a.lua") == "old a")
check("a file the repository dropped is moved away", read(root .. "/uchi/gone.lua") == nil and read(root .. "/.backup/uchi__gone.lua") == "removed upstream")
check("the stage is gone", read(root .. "/.update-tmp/.manifest") == nil)

-- cut short: main.lua already swapped, uchi/a.lua moved to the backup but its new copy not yet in place
os.execute("rm -rf " .. root)
write(root .. "/main.lua", "new main")
write(root .. "/.backup/main.lua", "old main")
write(root .. "/.backup/uchi/a.lua", "old a")
write(root .. "/.update-tmp/uchi/a.lua", "new a")
write(root .. "/.update-tmp/.applying", "1")
write(root .. "/.update-tmp/.manifest", "main.lua\nuchi/a.lua\n")
check("a resumed install finishes", Updater.applyStaged(root) == true and read(root .. "/uchi/a.lua") == "new a")
check("without losing the backup it had made", read(root .. "/.backup/main.lua") == "old main" and read(root .. "/.backup/uchi/a.lua") == "old a")
check("and leaves main.lua alone", read(root .. "/main.lua") == "new main")
os.execute("rm -rf " .. root)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
