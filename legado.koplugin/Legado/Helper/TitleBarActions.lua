local Device = require("device")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local IconButton = require("ui/widget/iconbutton")
local IconWidget = require("ui/widget/iconwidget")
local Button = require("ui/widget/button")
local util = require("util")
local Env = require("Legado.Helper.Env")
local FS = require("Legado.Helper.FS")

local M = {}
local icon_path_cache = {}

local function resolvePluginIcon(filename)
    local cached = icon_path_cache[filename]
    if cached ~= nil then return cached or nil end
    local path = FS.joinPath(Env.getPluginDirectory(), "Legado/res/icons/" .. filename)
    local found = util.fileExists(path) and path or false
    icon_path_cache[filename] = found
    return found or nil
end

function M.apply(menu, actions, defer_update)
    if not menu then return end
    menu._title_bar_actions = actions
    local tb = menu.title_bar
    if not (tb and tb.dimen and tb.titlebar_height) then return end

    local base_icon = (G_defaults and G_defaults:readSetting("DGENERIC_ICON_SIZE")) or 44
    local icon_size = tb._custom_icon_size
        or (tb.right_button and tb.right_button.width)
        or Screen:scaleBySize(base_icon * (tb.right_icon_size_ratio or 1))
    tb._custom_icon_size = icon_size
    local padding = tb.button_padding or Size.padding.default
    local widgets = {}
    for _, act in ipairs(actions) do
        local svg_path = act.svg and resolvePluginIcon(act.svg) or nil
        if svg_path then
            local btn = IconButton:new{
                icon = act.icon or "close",
                width = icon_size,
                height = icon_size,
                padding = padding,
                callback = act.callback,
                hold_callback = act.hold_callback,
                allow_flash = tb.right_icon_allow_flash,
                show_parent = tb.show_parent,
            }
            local img = IconWidget:new{
                file = svg_path,
                width = icon_size,
                height = icon_size,
            }
            if btn.image and btn.image.free then btn.image:free() end
            btn.image = img
            btn.horizontal_group[2] = img
            btn:update()
            widgets[#widgets + 1] = btn
        elseif act.icon then
            widgets[#widgets + 1] = IconButton:new{
                icon = act.icon,
                width = icon_size,
                height = icon_size,
                padding = padding,
                callback = act.callback,
                hold_callback = act.hold_callback,
                allow_flash = tb.right_icon_allow_flash,
                show_parent = tb.show_parent,
            }
        else
            widgets[#widgets + 1] = Button:new{
                text = act.text,
                bordersize = 0,
                padding_h = padding,
                text_font_size = 18,
                text_font_bold = false,
                callback = act.callback,
                hold_callback = act.hold_callback,
                show_parent = tb.show_parent,
            }
        end
    end
    widgets[#widgets + 1] = IconButton:new{
        icon = "close",
        icon_rotation_angle = tb.right_icon_rotation_angle,
        width = icon_size,
        height = icon_size,
        padding = padding,
        callback = tb.right_icon_tap_callback,
        hold_callback = tb.right_icon_hold_callback,
        allow_flash = tb.right_icon_allow_flash,
        show_parent = tb.show_parent,
    }

    local group = HorizontalGroup:new(widgets)
    local right_container = RightContainer:new{
        dimen = Geom:new{ w = tb.dimen.w, h = group:getSize().h },
        group,
    }

    local slot = tb._custom_right_slot
    if not slot then
        for i = 1, #tb do
            if tb[i] == tb.right_button then
                slot = i
                break
            end
        end
    end
    if slot then
        if tb[slot] and tb[slot].free then pcall(tb[slot].free, tb[slot]) end
        tb[slot] = right_container
        tb._custom_right_slot = slot
        tb.right_button = right_container
    end
    tb._custom_right_buttons = widgets
    tb.generateHorizontalLayout = function(self)
        local row = {}
        if self.left_button then table.insert(row, self.left_button) end
        for _, btn in ipairs(self._custom_right_buttons or {}) do
            table.insert(row, btn)
        end
        return #row > 0 and { row } or {}
    end
    tb.generateVerticalLayout = function(self)
        local layout = {}
        if self.left_button then table.insert(layout, { self.left_button }) end
        for _, btn in ipairs(self._custom_right_buttons or {}) do
            table.insert(layout, { btn })
        end
        return layout
    end
    local padding_h = tb.title_h_padding or Size.padding.large
    local left_w = tb.left_button and (tb.left_button.width + padding) or 0
    local right_w = group:getSize().w
    if tb.align == "center" then
        left_w = math.max(left_w, right_w)
        right_w = left_w
    end
    local max_w = math.max(1, tb.dimen.w - left_w - right_w - 2 * padding_h)
    if tb.title_widget and tb.title_widget.setMaxWidth then
        tb.title_widget:setMaxWidth(max_w)
    end
    if tb.subtitle_widget and tb.subtitle_widget.setMaxWidth and not tb.subtitle_fullwidth then
        tb.subtitle_widget:setMaxWidth(max_w)
    end
    if tb.inner_title_group then tb.inner_title_group:resetLayout() end
    if tb.inner_subtitle_group then tb.inner_subtitle_group:resetLayout() end
    if tb.title_group then tb.title_group:resetLayout() end
    if menu.mergeTitleBarIntoLayout and not menu._title_bar_actions_merge_patched then
        menu._title_bar_actions_merge_patched = true
        menu.mergeTitleBarIntoLayout = function(self)
            if self.no_title or not self.title_bar or not self.layout then return end
            local had_items = #self.layout > 0
            local title_bar_layout = Device.hasFewKeys and Device:hasFewKeys()
                and self.title_bar:generateVerticalLayout()
                or self.title_bar:generateHorizontalLayout()
            for i, row in ipairs(title_bar_layout) do
                table.insert(self.layout, i, row)
            end
            if self.selected then
                self.selected.y = had_items and (self.selected.y + #title_bar_layout) or 1
            end
            local focused = self.selected and self.layout[self.selected.y] and self.layout[self.selected.y][self.selected.x]
            local dirty_tb = false
            for _, row in ipairs(title_bar_layout) do
                for _, btn in ipairs(row) do
                    if btn ~= focused and btn.onUnfocus then
                        if (btn.image and btn.image.invert) or (btn.frame and btn.frame.invert) then
                            dirty_tb = true
                        end
                        btn:onUnfocus()
                    end
                end
            end
            if dirty_tb then
                UIManager:setDirty(self.title_bar.show_parent, "ui", self.title_bar.dimen)
            end
        end
    end
    if not defer_update and menu.layout and menu.updateItems then
        menu:updateItems(nil, true)
    end
    UIManager:setDirty(tb.show_parent, "ui", tb.dimen)
end

return M
