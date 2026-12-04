local Device = require("device")
local Screen = Device.screen
local Center = require("ui/widget/container/centercontainer")
local Frame = require("ui/widget/container/framecontainer")
local Input = require("ui/widget/container/inputcontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Text = require("ui/widget/textwidget")
local Font = require("ui/font")
local Size = require("ui/size")
local BB = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")

local Card = Input:extend{}
function Card:init()
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = self.menu.handle_hold_on_hold_release and "hold_release" or "hold", range = self.dimen } },
    }
    local border = Size.line.medium
    local max_w = self.dimen.w - 2 * (border + Size.padding.small)
    local title_text = (self.entry.book_title or self.entry.text or ""):gsub("[\r\n]+", " ")
    local author_text = type(self.entry.book_author) == "string" and self.entry.book_author:gsub("[\r\n]+", " ") or ""
    local cover = self.entry.state
    local children = { align = "center" }
    if cover then
        children[#children + 1] = cover
        children[#children + 1] = VerticalSpan:new{ width = Size.padding.tiny }
    end
    children[#children + 1] = Text:new{
        text = title_text,
        face = self.menu._grid_face,
        max_width = max_w,
    }
    if author_text ~= "" and self.menu._grid_sub_face then
        children[#children + 1] = Text:new{
            text = author_text,
            face = self.menu._grid_sub_face,
            fgcolor = BB.COLOR_DARK_GRAY,
            max_width = max_w,
        }
    end
    self[1] = Frame:new{ padding = 0, margin = 0, bordersize = border, color = BB.COLOR_WHITE,
        Center:new{ dimen = Geom:new{ w = self.dimen.w - 2 * border, h = self.dimen.h - 2 * border },
            VerticalGroup:new(children) } }
end
function Card:onTapSelect() return self.menu:onMenuSelect(self.entry) end
function Card:onHoldSelect() self.menu:onMenuHold(self.entry); return true end
function Card:onFocus() self[1].color = BB.COLOR_BLACK; return true end
function Card:onUnfocus() self[1].color = BB.COLOR_WHITE; return true end

local M = {}
function M.measure(menu)
    local w, h = menu.inner_dimen.w, menu.available_height
    local is_landscape = menu.screen_w > menu.screen_h
    local min_cols = is_landscape and 4 or 3
    local target_col_w = Screen:scaleByDPI(185)
    local columns = math.max(min_cols, math.min(6, math.floor(w / target_col_w + 0.35)))
    local cw = math.floor(w / columns)
    local base_size = menu.font_size or 20
    menu._grid_face = Font:getFace("smallinfofont", math.max(14, base_size - 2))
    menu._grid_sub_face = Font:getFace("infont", math.max(12, base_size - 5))
    local label = Text:new{ text = "书", face = menu._grid_face }
    local sub = Text:new{ text = "作", face = menu._grid_sub_face }
    local text_h = label:getSize().h + sub:getSize().h + Size.padding.tiny
    label:free(); sub:free()
    local pad = 2 * (Size.line.medium + Size.padding.small + Size.border.thin)
    local min_rows = is_landscape and 2 or 3
    local rows = math.max(min_rows, math.floor(h / (cw * 1.05 + text_h) + 0.5))
    local min_cover_h = Screen:scaleByDPI(100)
    while rows > 1 and math.floor(h / rows) - text_h - pad < min_cover_h do
        rows = rows - 1
    end
    local ch = math.floor(h / rows)
    menu._grid_columns = columns
    menu.perpage = columns * rows
    menu.item_dimen = Geom:new{ w = cw, h = ch }
    menu._cached_cover_h = math.max(1, math.min(ch - text_h - pad, math.floor((cw - pad) * 1.5)))
    menu._cached_cover_w = math.floor(menu._cached_cover_h * 2 / 3)
end

function M.render(menu, selected)
    menu.layout = {}
    menu.item_group:clear()
    menu.page_info:resetLayout()
    menu.return_button:resetLayout()
    menu.content_group:resetLayout()
    local start = (menu.page - 1) * menu.perpage
    local row, focus_row
    for i = 1, math.min(menu.perpage, #menu.item_table - start) do
        if (i - 1) % menu._grid_columns == 0 then
            row, focus_row = HorizontalGroup:new{}, {}
            table.insert(menu.item_group, row)
            table.insert(menu.layout, focus_row)
        end
        local entry = menu.item_table[start + i]
        entry.idx = start + i
        if entry.idx == menu.itemnumber then selected = i end
        local card = Card:new{ menu = menu, entry = entry, dimen = menu.item_dimen:copy() }
        table.insert(row, card)
        table.insert(focus_row, card)
    end
    menu:updatePageInfo(selected)
    if selected and menu._grid_columns and menu._grid_columns > 0 then
        local row_idx = math.floor((selected - 1) / menu._grid_columns) + 1
        local col_idx = ((selected - 1) % menu._grid_columns) + 1
        if menu.layout[row_idx] and menu.layout[row_idx][col_idx] then
            menu.selected = { x = col_idx, y = row_idx }
        end
    end
    menu:mergeTitleBarIntoLayout()
    UIManager:setDirty(menu.show_parent, "ui", menu.dimen)
end
return M
