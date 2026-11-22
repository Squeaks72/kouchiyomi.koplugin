--[[
    "Uchiyomi is further ahead": the progress prompt, drawn the way BookOrbit draws its own
    (bookorbit.koplugin's bookorbit_book_sheet.lua, promptBody + build) so the two read as one
    app on the Kobo: a sheet over the page with the cover, a chip saying what happened, both
    places side by side in a card (this device, and Uchiyomi's -- the one asking to be followed in
    bold, with the device it was read on and how long ago), "Jump to ..." and "Stay here" pills,
    and the setting that asked for the prompt one tap away.

    Manga differs from a book in one way that matters here: the other place is very often a
    different CHAPTER (five chapters read on the phone), not a later page of this one. So the
    places are named by chapter and page, never a bare percentage; the jump button names the
    chapter it opens; and a note says how far on it is and how it will open (already on this
    device, downloaded first, or streamed), because that is the cost of saying yes.

    Closing it any way but the jump button is Stay, as in BookOrbit.

    Needs BookOrbit's toolkit (uchi/ui_theme). `ProgressSheet.show` returns false when it is not
    installed, or when drawing failed, and the caller falls back to a plain ConfirmBox.
--]]

local UIManager = require("ui/uimanager")

local ProgressSheet = {}

--- "2 h ago" etc., BookOrbit's own wording when its toolkit is there.
function ProgressSheet.ago(ts)
    local Theme = require("uchi/ui_theme")
    if not (Theme.available and Theme.MenuUI.ago) then return nil end
    local ok, s = pcall(Theme.MenuUI.ago, ts)
    return ok and s or nil
end

--- Uchiyomi's place as one line: "Ch. 17, page 3 of 22, Pixel 8, 2 h ago".
function ProgressSheet.thereLine(where, seen)
    local parts = { where }
    if type(seen) == "table" then
        if type(seen.device) == "string" and seen.device ~= "" then parts[#parts + 1] = seen.device end
        local when = seen.at and ProgressSheet.ago(seen.at)
        if when then parts[#parts + 1] = when end
    end
    return table.concat(parts, ", ")
end

--[[
    opts:
      title        series title (bold, first line of the head)
      sub          the chapter that is open, under the title
      cover        a cover file, else the open document's first page
      here         this device's place ("Ch. 12, page 8 of 20")
      there        Uchiyomi's place, without device/time ("Ch. 17, page 3 of 22")
      seen         { device, at } for the Uchiyomi line, or nil
      fetch_seen   function() -> seen, run after the sheet is up when `seen` is nil
      chip         words on the chip ("Uchiyomi is further ahead")
      jump_label   the dark pill ("Jump to Ch. 17")
      note         a line under the buttons (how far, how it opens), or nil
      setting_label, setting_value   the settings row ("When Uchiyomi is on a later chapter", "Ask")
      on_jump, on_stay, on_settings
--]]
function ProgressSheet.show(plugin, opts)
    local Theme = require("uchi/ui_theme")
    if not Theme.available then return false end
    local ok, page = pcall(ProgressSheet._show, plugin, opts, Theme)
    if ok and page then return page end
    require("logger").warn("kouchiyomi: progress sheet failed:", tostring(page))
    return false
end

function ProgressSheet._show(plugin, opts, Theme)
    local _ = plugin.i18n._
    local UI, MenuUI, MenuPage, Metrics = Theme.UI, Theme.MenuUI, Theme.MenuPage, Theme.Metrics
    local INK, px = Theme.INK, Theme.px
    local text, vstack, hstack, space, icon = UI.text, UI.vstack, UI.hstack, UI.space, UI.icon

    local function cover(w, h)
        if opts.cover then return UI.cover({ title = opts.title or "" }, w, h, { path = opts.cover }) end
        local doc = plugin.ui and plugin.ui.document
        local got, bb = pcall(function() return doc and doc.getCoverPageImage and doc:getCoverPageImage() end)
        if got and bb then
            local ImageWidget = require("ui/widget/imagewidget")
            return ImageWidget:new{ image = bb, width = w, height = h, scale_factor = 0, image_disposable = true }
        end
        return UI.cover({ title = opts.title or "" }, w, h, {})
    end

    local function head(page, w)
        local inset = MenuUI.tapInset(24)
        local cw, ch = px(52), px(78)
        local close = MenuUI.iconButton("x", { kind = "close" })
        local tw = w - cw - px(14) - close:getSize().w + inset
        -- Built afresh each time: a rebuild frees the old tree, image included.
        local row = hstack({ w = w + inset, valign = "top", gap = px(14) }, {
            cover(cw, ch),
            vstack({ w = tw - px(14) }, {
                text(opts.title or "", { s = 18, b = true, w = tw - px(14), data = true }),
                (opts.sub and opts.sub ~= "") and text(opts.sub, { s = 13, col = INK.g4, w = tw - px(14), data = true }) or false,
                space(nil, px(6)),
                MenuUI.chip(opts.chip, { icon = "arrow-up-right", ink = true }),
            }),
            close,
        })
        return UI.overlay(w, row:getSize().h, { { widget = row } })
    end

    -- This device's place beside Uchiyomi's, Uchiyomi's in bold: it is the one asking to be followed.
    local function positions(page, w)
        local pad = px(16)
        local pw = w - 2 * pad
        local function position(glyph, label, value, bold)
            -- A long chapter line takes two lines rather than an ellipsis eating the page number.
            local vw = math.floor(pw * 0.62)
            local v = text(value, { s = 14, b = bold, col = bold and INK.black or INK.g4, data = true, w = vw, lines = 2, align = "right" })
            return hstack({ w = pw, h = math.max(px(40), v:getSize().h + px(12)), gap = px(12) }, {
                icon(glyph, px(20), { sw = 2 }),
                text(label, { s = 15, w = pw - px(20) - 2 * px(12) - v:getSize().w }),
                v,
            })
        end
        local there = ProgressSheet.thereLine(opts.there, page.seen)
        return MenuUI.card(w, {
            position("tablet", _("This device"), opts.here or "?"),
            UI.rect(pw, MenuUI.hair(), INK.gb),
            position("cloud", _("Uchiyomi"), there, true),
        }, { vpad = 4 })
    end

    local function body(page, w)
        local half = math.floor((w - px(10)) / 2)
        local buttons = hstack({ w = w, gap = px(10) }, {
            MenuUI.pill(opts.jump_label, { icon = "arrow-right", w = half, action = { kind = "prompt-jump" } }),
            MenuUI.pill(_("Stay here"), { kind = "outline", w = w - half - px(10), action = { kind = "prompt-stay" } }),
        })
        local items = {
            head(page, w),
            space(nil, px(14)),
            positions(page, w),
            space(nil, px(14)),
            buttons,
        }
        if opts.note then
            table.insert(items, space(nil, px(10)))
            table.insert(items, hstack({ w = w, gap = px(8), valign = "top" }, {
                icon("info", px(16), { sw = 2.25 }),
                text(opts.note, { s = 13, col = INK.g3, w = w - px(24), lines = 2 }),
            }))
        end
        if opts.setting_label then
            table.insert(items, space(nil, px(8)))
            table.insert(items, MenuUI.row(w, {
                icon = "sliders-horizontal",
                label = opts.setting_label,
                value = opts.setting_value,
                chevron = true,
                h = 48,
                action = { kind = "prompt-settings" },
            }))
        end
        return items
    end

    -- BookOrbit's panel: a centred card on a wide screen, a sheet along the bottom edge otherwise.
    local function build(page, sw, sh)
        local mx = MenuUI.mx()
        local wide = Metrics.layoutW() >= 700
        local panel_w = wide and math.min(px(520), sw - 2 * mx) or sw
        local pad = wide and px(20) or mx
        local w = panel_w - 2 * pad
        local content = vstack({ w = panel_w, pad = { px(18), pad, px(wide and 18 or 14), pad } }, body(page, w))
        local ph = content:getSize().h
        local x = wide and math.floor((sw - panel_w) / 2) or 0
        local y = wide and (sh - ph - px(24)) or (sh - ph)
        local line = math.max(1, px(1.5))
        local r = px(16)
        local panel
        if wide then
            panel = UI.box({ w = panel_w, h = ph, radius = r, border = line, border_col = INK.black, bg = INK.white }, content)
        else
            -- Rounded at the top with a black rule along it, square at the bottom edge.
            panel = UI.overlay(panel_w, ph, {
                { widget = UI.rect(panel_w, ph, INK.black, r) },
                { widget = UI.rect(panel_w, r, INK.black), y = ph - r },
                { widget = UI.rect(panel_w, ph - line, INK.white, r), y = line },
                { widget = UI.rect(panel_w, r, INK.white), y = ph - r },
                { widget = content },
            })
        end
        page.panel_rect = require("ui/geometry"):new{ x = x, y = y, w = panel_w, h = ph }
        return UI.overlay(sw, sh, { { widget = panel, x = x, y = y } })
    end

    local function onAction(page, action)
        local kind = action.kind
        if kind == "prompt-jump" then
            page.prompt_resolved = true
            page:close()
            if opts.on_jump then opts.on_jump() end
        elseif kind == "prompt-settings" then
            -- Asking about the setting is not an answer to the question: it stays a Stay.
            page:close()
            if opts.on_settings then UIManager:tickAfterNext(opts.on_settings) end
        else
            page:close()   -- prompt-stay, close
        end
        return true
    end

    -- The sheet keeps a copy of the screen as its backdrop: paint whatever just closed (another dialog, a sheet)
    -- away first, or its ghost is kept under this one.
    UIManager:forceRePaint()
    local page = MenuPage:new{
        name = "kouchiyomi_progress_prompt",
        backdrop = true,
        dismiss_outside = true,
        build = build,
        on_action = onAction,
        seen = opts.seen,
        on_close = function(closed)
            if closed.prompt_resolved then return end
            closed.prompt_resolved = true
            if opts.on_stay then opts.on_stay() end
        end,
    }
    UIManager:show(page, "ui")

    -- Where and when, looked up behind the sheet so opening it never waits on the server (BookOrbit does the same).
    if not opts.seen and opts.fetch_seen then
        UIManager:scheduleIn(0.3, function()
            if page.closed then return end
            local got, seen = pcall(opts.fetch_seen)
            if page.closed or not got or type(seen) ~= "table" or not (seen.at or seen.device) then return end
            page.seen = seen
            page:refresh()
        end)
    end
    return page
end

--- BookOrbit's toast when its toolkit is there, KOReader's InfoMessage otherwise.
function ProgressSheet.toast(plugin, message)
    local Theme = require("uchi/ui_theme")
    if Theme.available then
        local ok = pcall(Theme.Toast.show, message)
        if ok then return end
    end
    plugin:notify(message, "info")
end

return ProgressSheet
