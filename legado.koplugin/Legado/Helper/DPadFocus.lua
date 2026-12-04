
local Device = require("device")
local Event = require("ui/event")

local M = {}

local function has_dpad()
    return Device:hasDPad() == true
end

local function has_keyboard()
    return Device:hasKeyboard() == true
end

function M.unfocusManager(fm)
    if not fm then return end
    local item = fm.getFocusItem and fm:getFocusItem()
    if not item then return end
    if item.handleEvent then
        pcall(item.handleEvent, item, Event:new("Unfocus"))
    elseif item.onUnfocus then
        pcall(item.onUnfocus, item)
    end
end

function M.disableEmbedded(widget, items)
    if not widget then return end
    widget.key_events = {}
    if not has_dpad() then return end
    M.unfocusManager(widget)
    if type(items) == "table" then
        for _, item in ipairs(items) do
            if item and item.onUnfocus then
                pcall(item.onUnfocus, item)
            end
        end
    end
end

function M.bindMenuToggle(widget, opts)
    if not (widget and has_dpad()) then return end
    opts = opts or {}

    widget.key_events = widget.key_events or {}
    widget.key_events.LeftButtonTap = nil
    widget.key_events.FocusTopOrList = { { "Menu" } }

    if not widget._dpad_wrapped_update_items and type(widget.updateItems) == "function" then
        widget._dpad_wrapped_update_items = true
        local orig_update = widget.updateItems
        function widget:updateItems(...)
            if self._dpad_menu_pos then self._dpad_menu_pos.list = nil end
            return orig_update(self, ...)
        end
    end

    if not widget._dpad_wrapped_set_controls and type(widget.setControls) == "function" then
        widget._dpad_wrapped_set_controls = true
        local orig_set_controls = widget.setControls
        function widget:setControls(...)
            self._dpad_menu_pos = nil
            return orig_set_controls(self, ...)
        end
    end

    function widget:onFocusTopOrList()
        if not (self.layout and #self.layout > 0) then return true end
        local top_y, top_rows
        if opts.get_top_range then
            top_y, top_rows = opts.get_top_range(self)
        else
            top_y, top_rows = 1, (#self.layout >= 2) and 1 or 0
        end
        if not top_y then return true end

        local first_list_y = top_y + (top_rows or 1)
        local cur = self.selected
        local cur_y = cur and cur.y
        local mem = self._dpad_menu_pos
        if not mem then
            mem = {}
            self._dpad_menu_pos = mem
        end

        if cur_y and cur_y >= top_y and cur_y < first_list_y then
            mem.top = { x = cur.x or 1, y = cur_y }
            local pos = mem.list
            local y = (pos and pos.y and pos.y >= first_list_y and self.layout[pos.y]) and pos.y or first_list_y
            local row = self.layout[y]
            if row then
                local x = (opts.remember_x and pos and pos.x and row[pos.x]) and pos.x or 1
                self:moveFocusTo(x, y)
            end
        else
            mem.list = (cur_y and cur_y >= first_list_y)
                and (opts.remember_x and { x = cur.x, y = cur_y } or { y = cur_y })
                or nil
            local pos = mem.top
            local y = (pos and pos.y and pos.y >= top_y and pos.y < first_list_y and self.layout[pos.y])
                and pos.y or top_y
            local top_row = self.layout[y]
            local x
            if pos and pos.y == y and pos.x and top_row and top_row[pos.x] then
                x = pos.x
            else
                local req_x = opts.get_top_x and opts.get_top_x(self, y) or 1
                x = (top_row and #top_row > 0) and math.max(1, math.min(req_x, #top_row)) or 1
            end
            self:moveFocusTo(x, y)
        end
        return true
    end
end

function M.bindRightHoldOrMove(widget, fallback_on_right)
    if not (widget and has_dpad()) then return end
    widget.key_events = widget.key_events or {}
    widget.key_events.FocusRight = nil
    widget.key_events.Right = { { "Right" } }

    function widget:onRight()
        local row = self.layout and self.selected and self.layout[self.selected.y]
        if row and #row > 1 then
            return self:onFocusMove({ 1, 0 })
        end
        if self.sendHoldEventToFocusedWidget then
            return self:sendHoldEventToFocusedWidget()
        end
        if fallback_on_right then
            return fallback_on_right(self)
        end
        return true
    end
end

function M.bindBackClearFilter(widget, has_filter_fn, clear_filter_fn)
    if not (widget and has_dpad() and not widget._dpad_wrapped_on_close) then return end
    widget._dpad_wrapped_on_close = true
    local orig_on_close = widget.onClose
    function widget:onClose()
        if has_filter_fn and has_filter_fn(self) then
            if clear_filter_fn then clear_filter_fn(self) end
            return true
        end
        if orig_on_close then
            return orig_on_close(self)
        end
        return true
    end
end

function M.bindKeyboard(widget, event_name, keys, callback)
    if not (widget and has_keyboard()) then return end
    widget.key_events = widget.key_events or {}
    widget.key_events[event_name] = keys
    widget["on" .. event_name] = function(self)
        if callback then callback(self) end
        return true
    end
end

function M.updateKeepFocus(menu, target_item, no_recalculate_dimen)
    if not menu then return end
    local cur_idx = nil
    if has_dpad() and target_item and type(menu.item_table) == "table" then
        for idx, row_item in ipairs(menu.item_table) do
            if row_item == target_item then
                cur_idx = idx
                break
            end
        end
    end
    menu:updateItems(cur_idx, no_recalculate_dimen)
end

return M
