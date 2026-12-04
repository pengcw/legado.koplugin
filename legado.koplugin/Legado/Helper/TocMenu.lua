local BD = require("ui/bidi")
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Device = require("device")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")

local H = require("Legado/Helper")
local DPadFocus = require("Legado.Helper.DPadFocus")

local Screen = Device.screen

local TocMenu = Menu:extend{
    name = "toc_menu",
    title = "目录",
    align_baselines = true,
    is_borderless = true,
    line_color = Blitbuffer.COLOR_WHITE,
    covers_fullscreen = true,
    single_line = true,
    is_enable_shortcut = false,
    toc_items_per_page_default = 14,

    raw_toc = nil,
    expanded_nodes = nil,
    has_volume = false,
    expand_button = nil,
    collapse_button = nil,
    toc_indent = nil,
}

function TocMenu.getTocSettings(default_per_page)
    local items_per_page = G_reader_settings:readSetting("toc_items_per_page")
        or default_per_page
        or TocMenu.toc_items_per_page_default
    local items_font_size = G_reader_settings:readSetting("toc_items_font_size")
        or Menu.getItemFontSize(items_per_page)
    local items_with_dots = G_reader_settings:nilOrTrue("toc_items_with_dots")
    return items_per_page, items_font_size, items_with_dots
end

function TocMenu:mergeTitleBarIntoLayout()
    if self.no_title then return end
    Menu.mergeTitleBarIntoLayout(self)
end

function TocMenu:setupTitleBarActions(on_sort, on_refresh)
    local actions = {}
    if H.is_func(on_sort) then
        table.insert(actions, { id = "sort", svg = "sort.svg", icon = "appbar.menu", callback = on_sort })
    end
    if H.is_func(on_refresh) then
        table.insert(actions, { id = "refresh", icon = "cre.render.reload", callback = on_refresh })
    end
    if #actions > 0 then
        require("Legado.Helper.TitleBarActions").apply(self, actions)
    end
end

function TocMenu:generateEmptyViewItemTable()
    return {{
        text = "目录为空",
        dim = true,
        select_enabled = false,
    }}
end

function TocMenu:renderChapters(chapters, opts)
    opts = opts or {}
    if opts.reset_expanded then
        self.expanded_nodes = nil
    end
    if H.is_tbl(chapters) and #chapters > 0 then
        self.raw_toc = self:generateRawToc(chapters)
        if not self.expanded_nodes then
            self.expanded_nodes = {}
            self:ensureChapterExpanded(self.raw_toc)
        end
        self.item_table = self:buildVisibleItems()
        self.multilines_show_more_text = false
        self.items_per_page = nil
        self.single_line = true
    else
        self.raw_toc = nil
        self.item_table = self:generateEmptyViewItemTable()
        self.multilines_show_more_text = true
        self.items_per_page = 1
        self.single_line = false
    end
    Menu.updateItems(self, nil, opts.no_recalculate_dimen)
end

function TocMenu:initDPadKeys()
    DPadFocus.bindRightHoldOrMove(self, Menu.onRight)
end

function TocMenu:initButtons()
    local items_per_page = self.items_per_page or self.toc_items_per_page_default
    local scaled_icon = math.floor(Screen:getHeight() / items_per_page * 2 / 5)
    local icon_size = math.max(Screen:scaleBySize(16), math.min(Screen:scaleBySize(32), scaled_icon))
    local button_width = math.max(Screen:scaleBySize(32), icon_size + Screen:scaleBySize(12))

    self.expand_button = Button:new{
        icon = "control.expand",
        icon_rotation_angle = BD.mirroredUILayout() and 180 or 0,
        width = button_width,
        icon_width = icon_size,
        icon_height = icon_size,
        bordersize = 0,
        show_parent = self,
        callback = function(raw_index) self:expandToc(raw_index) end,
        onTapSelectButton = function() end,
    }
    self.collapse_button = Button:new{
        icon = "control.collapse",
        width = button_width,
        icon_width = icon_size,
        icon_height = icon_size,
        bordersize = 0,
        show_parent = self,
        callback = function(raw_index) self:collapseToc(raw_index) end,
        onTapSelectButton = function() end,
    }

    local items_font_size = self.items_font_size or Menu.getItemFontSize(items_per_page)
    local face = Font:getFace("smallinfofont", items_font_size)
    if face then
        local tmp = TextWidget:new{
            text = "    ",
            face = face,
        }
        self.toc_indent = tmp:getSize().w
        tmp:free()
    else
        self.toc_indent = Screen:scaleBySize(24)
    end
end

function TocMenu:isDescSort()
    return false
end

function TocMenu:getHighlightedChapterIndex()
    return nil
end

function TocMenu:formatChapterMandatory(_ch, _is_volume, _highlighted_idx)
    return ""
end

function TocMenu:generateRawToc(chapters)
    local is_desc_sort = self:isDescSort()
    local highlighted_idx = self:getHighlightedChapterIndex()

    local has_volume = false
    for _, ch in ipairs(chapters) do
        if ch.isVolume == true then
            has_volume = true
            break
        end
    end
    self.has_volume = has_volume

    local button_width = self.expand_button and self.expand_button.width or 0
    self.state_w = has_volume and button_width or 0

    local raw_list = {}
    if has_volume then
        local groups = {}
        local cur_group = nil
        for _, ch in ipairs(chapters) do
            if ch.isVolume == true then
                cur_group = {
                    volume = ch,
                    chapters = {},
                }
                table.insert(groups, cur_group)
            else
                if not cur_group then
                    cur_group = {
                        volume = nil,
                        chapters = {},
                    }
                    table.insert(groups, cur_group)
                end
                table.insert(cur_group.chapters, ch)
            end
        end

        if is_desc_sort then
            local rev_groups = {}
            for i = #groups, 1, -1 do
                table.insert(rev_groups, groups[i])
            end
            groups = rev_groups
            for _, grp in ipairs(groups) do
                local rev_chs = {}
                for i = #grp.chapters, 1, -1 do
                    table.insert(rev_chs, grp.chapters[i])
                end
                grp.chapters = rev_chs
            end
        end

        for _, grp in ipairs(groups) do
            if grp.volume then
                table.insert(raw_list, {
                    chapter = grp.volume,
                    is_volume = true,
                    depth = 1,
                })
            end
            for _, ch in ipairs(grp.chapters) do
                table.insert(raw_list, {
                    chapter = ch,
                    is_volume = false,
                    depth = grp.volume and 2 or 1,
                })
            end
        end
    else
        if is_desc_sort then
            for i = #chapters, 1, -1 do
                table.insert(raw_list, { chapter = chapters[i], is_volume = false, depth = 1 })
            end
        else
            for _, ch in ipairs(chapters) do
                table.insert(raw_list, { chapter = ch, is_volume = false, depth = 1 })
            end
        end
    end

    local raw_toc = {}
    for i, entry in ipairs(raw_list) do
        local ch = entry.chapter
        local is_volume = entry.is_volume
        local depth = entry.depth
        local mandatory = self:formatChapterMandatory(ch, is_volume, highlighted_idx) or ""

        raw_toc[i] = {
            raw_index = i,
            chapters_index = ch.chapters_index,
            text = ch.title or tostring(ch.chapters_index),
            isVolume = is_volume,
            chapter = ch,
            depth = depth,
            indent = has_volume and ((self.toc_indent or 0) * (depth - 1)) or 0,
            bold = is_volume or (highlighted_idx ~= nil and ch.chapters_index == highlighted_idx),
            mandatory = mandatory,
            bidi_wrap_func = BD.auto,
        }
    end

    local next_depth = 0
    for i = #raw_toc, 1, -1 do
        local item = raw_toc[i]
        if item.depth < next_depth then
            item.has_children = true
        end
        next_depth = item.depth
    end

    return raw_toc
end

function TocMenu:ensureChapterExpanded(raw_toc)
    local highlighted_idx = self:getHighlightedChapterIndex()
    local target_raw_idx = nil
    if H.is_num(highlighted_idx) then
        for i, item in ipairs(raw_toc) do
            if item.chapters_index == highlighted_idx and not item.isVolume then
                target_raw_idx = i
                break
            end
        end
    end

    if target_raw_idx then
        local depth = raw_toc[target_raw_idx].depth
        for i = target_raw_idx - 1, 1, -1 do
            if depth > raw_toc[i].depth then
                depth = raw_toc[i].depth
                self.expanded_nodes[i] = true
                if depth == 1 then break end
            end
        end
    elseif self.has_volume and raw_toc[1] and raw_toc[1].has_children then
        self.expanded_nodes[1] = true
    end
end

function TocMenu:buildVisibleItems()
    if not self.has_volume then
        return self.raw_toc
    end

    local visible = {}
    local hidden_depth = nil
    for i, item in ipairs(self.raw_toc) do
        if hidden_depth and item.depth > hidden_depth then
        else
            hidden_depth = nil
            if item.has_children then
                if self.expanded_nodes[i] then
                    item.state = self.collapse_button:new{
                        callback = function() self:collapseToc(i) end,
                    }
                else
                    item.state = self.expand_button:new{
                        callback = function() self:expandToc(i) end,
                    }
                    hidden_depth = item.depth
                end
            else
                item.state = nil
            end
            table.insert(visible, item)
        end
    end
    return visible
end

function TocMenu:expandToc(raw_index)
    if not self.expanded_nodes[raw_index] then
        self.expanded_nodes[raw_index] = true
        self:refreshVisibleItems(raw_index)
    end
end

function TocMenu:collapseToc(raw_index)
    if self.expanded_nodes[raw_index] then
        self.expanded_nodes[raw_index] = nil
        self:refreshVisibleItems(raw_index)
    end
end

function TocMenu:toggleTocNode(raw_index)
    if self.expanded_nodes[raw_index] then
        self:collapseToc(raw_index)
    else
        self:expandToc(raw_index)
    end
end

function TocMenu:expandAll()
    for i, item in ipairs(self.raw_toc or {}) do
        if item.has_children then
            self.expanded_nodes[i] = true
        end
    end
    self:refreshVisibleItems()
end

function TocMenu:collapseAll()
    self.expanded_nodes = {}
    self:refreshVisibleItems()
end

function TocMenu:refreshVisibleItems(target_raw_index)
    self.item_table = self:buildVisibleItems()
    local target_v_idx = nil
    if target_raw_index then
        for v_idx, item in ipairs(self.item_table) do
            if item.raw_index == target_raw_index then
                target_v_idx = v_idx
                break
            end
        end
    end
    self:switchItemTable(nil, self.item_table, target_v_idx or -1)
end

function TocMenu:onMenuSelect(item, pos)
    if not item then return true end
    if item.select_enabled == false then return true end

    local do_toggle = false
    if item.isVolume then
        do_toggle = true
    elseif item.state and pos and pos.x then
        local x = (BD.mirroredUILayout() and (1 - pos.x) or pos.x) * self.item_dimen.w
        local start = (self.items_padding or Size.padding.fullscreen) + (item.indent or 0)
        do_toggle = x >= start and x < start + item.state.width
    end

    if do_toggle and item.has_children then
        self:toggleTocNode(item.raw_index)
        return true
    end

    if item.isVolume then
        return true
    end

    return Menu.onMenuSelect(self, item)
end

function TocMenu:onMenuHold(item)
    if not (item and type(item.text) == "string" and item.text ~= "") then
        return true
    end
    UIManager:show(InfoMessage:new{
        text = item.text,
        show_icon = false,
    })
    return true
end

return TocMenu
