local plugin_dir = os.getenv("KOUCHIYOMI_DIR") or "."
package.path = plugin_dir .. "/?.lua;" .. package.path
local Whole = require("uchi/wholenum")
local pass, fail = 0, 0
local function check(name, cond, extra)
    if cond then pass = pass + 1; print("PASS", name) else fail = fail + 1; print("FAIL", name, tostring(extra)) end
end
local function ch(n) return { metadata = { number = tostring(n), numberSort = n } } end
local on, off = { whole_chapters_only = true }, {}
check("12.5 is fractional", Whole.isFractional(ch(12.5)))
check("12 is whole", not Whole.isFractional(ch(12)))
check("12.0 string is whole", not Whole.isFractional({ metadata = { number = "12.0" } }))
check("no number is not fractional", not Whole.isFractional({ metadata = {} }) and not Whole.isFractional(nil))
check("off skips nothing", not Whole.skips(off, ch(1.5)) and not Whole.skips(nil, ch(1.5)))
check("on skips 1.5, keeps 2", Whole.skips(on, ch(1.5)) and not Whole.skips(on, ch(2)))
local list = { ch(1), ch(1.5), ch(2) }
check("array filtered", #Whole.filter(on, list) == 2 and #list == 3)
local page = Whole.filter(on, { content = list, totalPages = 3, last = true })
check("page keeps meta", #page.content == 2 and page.totalPages == 3 and page.last == true)
check("off returns same list", Whole.filter(off, list) == list)
print(string.format("%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
