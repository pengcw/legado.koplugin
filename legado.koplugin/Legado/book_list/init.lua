local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Screen = Device.screen
local NetworkMgr = require("ui/network/manager")
local Font = require("ui/font")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local ImageWidget = require("ui/widget/imagewidget")
local Menu = require("ui/widget/menu")
local util = require("util")
local UIManager = require("ui/uimanager")
local Geom = require("ui/geometry")
local Size = require("ui/size")

local H = require("Legado/Helper")
local TaskQueue = require("Legado.task.v2")
local Backend = require("Legado/Backend")
local Probe = require("Legado.Helper.Probe")

local M = Menu:extend{
    _active_batch = nil,
    _debounce_timer_cancel = nil,
    _cover_debounce_pending = false,
    _cover_batch_running = false,
    _is_closed = nil,
    is_enable_shortcut = false,
    _last_page = nil,
    _last_page_ids = nil,
    _cover_path = nil,
}

function M:mergeTitleBarIntoLayout()
    if self.no_title then return end
    Menu.mergeTitleBarIntoLayout(self)
end

function M:init()
    self._is_closed = false
    self._cover_debounce_pending = false
    self._cover_batch_running = false
    self._last_page = nil
    self._last_page_ids = nil
    self._cover_path = {}
    self._active_batch = nil
    Menu.init(self)
end

function M:_coverPath(cache_id)
    if not (H.is_str(cache_id) and cache_id ~= "") then return nil end
    local p = self._cover_path[cache_id]
    if p ~= nil then return p and p or nil end
    p = Backend:get_default_cover_cache(cache_id)
    self._cover_path[cache_id] = p or false
    return p
end

function M:_forgetCoverPath(cache_id)
    if not (H.is_str(cache_id) and cache_id ~= "") then return end
    self._cover_path[cache_id] = nil
end

function M:onShow()
    self._is_closed = false
end

function M:onShowWidget()
    self:onShow()
end

function M:resetCoverCheck()
    self._last_page = nil
    self._last_page_ids = nil
    self._cover_path = {}
end

function M:_isCoverEnabled()
    return self.show_cover
        and H.is_tbl(self.item_table)
        and #self.item_table > 0
        and not self:_isEmptyHint()
end

local function downloadCover(url, book_cache_id)
    if type(book_cache_id) ~= "string" or book_cache_id == "" then return false end
    local cover_cache_path = Backend:get_default_cover_cache(book_cache_id)
    local exists = cover_cache_path and util.fileExists(cover_cache_path)
    if not exists and type(url) == "string" and url ~= "" then
        cover_cache_path = Backend:download_cover_img(book_cache_id, url)
        exists = cover_cache_path and util.fileExists(cover_cache_path)
    end
    return exists == true
end

local function freeItemState(item)
    if type(item) == "table" and item.state then
        if item.state.free then
            pcall(item.state.free, item.state)
        end
        item.state = nil
    end
end

local function buildCoverState(item, cover_w, cover_h, cover_cache_path)
    if type(item) ~= "table" then return nil end
    freeItemState(item)
    item._is_cover_state = true

    local border = Size.border.thin
    local in_w, in_h = math.max(1, cover_w - 2 * border), math.max(1, cover_h - 2 * border)
    if cover_cache_path and util.fileExists(cover_cache_path) then
        item.state = FrameContainer:new{
            width = cover_w, height = cover_h,
            bordersize = border, margin = 0, padding = 0,
            color = Blitbuffer.COLOR_DARK_GRAY,
            CenterContainer:new{
                dimen = Geom:new{ w = in_w, h = in_h },
                ImageWidget:new{
                    file = cover_cache_path,
                    width = in_w,
                    height = in_h,
                    scale_factor = 0,
                    file_do_cache = false,
                    alpha = false,
                    use_legacy_image_scaling = true,
                }
            }
        }
        return cover_cache_path
    end

    item.state = FrameContainer:new{
        width = cover_w, height = cover_h,
        bordersize = border, margin = 0, padding = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = in_w, h = in_h },
            TextBoxWidget:new{
                text = "⛶",
                face = Font:getFace("cfont", math.max(1, math.floor(in_h * 0.2))),
                width = in_w, alignment = "center",
            }
        }
    }
    return nil
end

local function collectMissingCovers(self, idx_offset, items_on_page)
    local missing = {}
    local seen = {}
    for idx = 1, items_on_page do
        local item = self.item_table[idx_offset + idx]
        local key = item and (self.load_cover and item or item.cache_id)
        if key and key ~= "" then
            if not self.load_cover and not item.cover_url then
                local bookinfo = Backend:getBookInfoCache(item.cache_id)
                item.cover_url = bookinfo and bookinfo.coverUrl
            end
            if item.cover_url and item.cover_url ~= ""
               and not item._is_cover_loaded and not item._cover_failed
               and not seen[key] then
                missing[#missing + 1] = { item = item }
                seen[key] = true
            end
        end
    end
    return missing
end

function M:_updateCoverItems()
    local perpage = self.perpage
    local current_page = self.page
    local total_items = #self.item_table
    local idx_offset = (current_page - 1) * perpage
    local cover_h = self._cached_cover_h
    local cover_w = self._cached_cover_w

    local items_on_page = math.min(perpage, total_items - idx_offset)
    for _, it in ipairs(self.item_table) do
        freeItemState(it)
    end
    if cover_h then
        for idx = 1, items_on_page do
            local item = self.item_table[idx_offset + idx]
            if not self.load_cover or item.cover_url then
                local path = item.cover_path or self:_coverPath(item.cache_id)
                item._is_cover_loaded = buildCoverState(item, cover_w, cover_h, path)
            end
        end
    end

    if not cover_h or items_on_page <= 0 then return end

    local page_changed = (self._last_page ~= current_page
                          or not self._last_page_ids
                          or #self._last_page_ids ~= items_on_page)
    if not page_changed then
        for idx = 1, items_on_page do
            local it = self.item_table[idx_offset + idx]
            local cid = self.load_cover and it or it.cache_id
            if cid ~= self._last_page_ids[idx] then
                page_changed = true
                break
            end
        end
    end
    if not page_changed then return end
    if self._active_batch and self._active_batch.cancel then
        self._active_batch.cancel()
        self._active_batch = nil
    end
    self._cover_batch_running = false

    if self._cover_debounce_pending and self._debounce_timer_cancel then
        self._debounce_timer_cancel()
        self._debounce_timer_cancel = nil
        self._cover_debounce_pending = false
    end

    self._last_page = current_page
    local new_page_ids = {}
    for idx = 1, items_on_page do
        local it = self.item_table[idx_offset + idx]
        new_page_ids[idx] = self.load_cover and it or it.cache_id
    end
    self._last_page_ids = new_page_ids

    if #collectMissingCovers(self, idx_offset, items_on_page) == 0 then return end

    self._cover_debounce_pending = true
    self._debounce_timer_cancel = TaskQueue.delay(1, function()
        self._debounce_timer_cancel = nil
        self._cover_debounce_pending = false
        if self._is_closed or not UIManager:isWidgetShown(self._container or self) then return end
        if self.page ~= current_page then return end
        local online = NetworkMgr:isConnected()
        if not online and not self.load_cover then
            self._last_page_ids = nil
            return
        end

        local missing = collectMissingCovers(self, idx_offset, items_on_page)
        if #missing == 0 then return end

        local total_covers = #missing
        local action_name = string.format("batch_page_%d", current_page)
        local t_batch_start = Probe.start("Cover", action_name, string.format("covers=%d", total_covers), string.format("(timeout: %d covers, concurrency=4)", total_covers))
        local success_count = 0
        local pending_refresh = false
        self._cover_batch_running = true

        self._active_batch = TaskQueue.batch(missing, function(req, idx, ctx)
            if ctx and ctx.is_cancelled and ctx:is_cancelled() then
                return false, "cancelled"
            end
            if self.load_cover then return self.load_cover(req.item, online) end
            local ok = downloadCover(req.item.cover_url, req.item.cache_id)
            if not ok then
                return false, "download_failed"
            end
            return true
        end, {
            concurrency = 4,
            engine = "copas",
            on_item = function(idx, success, res)
                if self._is_closed or self._last_page_ids ~= new_page_ids then return end
                if success then success_count = success_count + 1 end
                local req = missing[idx]
                if not success and req and req.item then
                    req.item._cover_failed = true
                elseif self.load_cover then
                    req.item.cover_path = res
                elseif req and req.item then
                    self:_forgetCoverPath(req.item.cache_id)
                end
                if self._is_closed or self.page ~= current_page then return end
                if success and req and req.item and not pending_refresh then
                    pending_refresh = true
                    UIManager:nextTick(function()
                        pending_refresh = false
                        if not self._is_closed and self._last_page_ids == new_page_ids then
                            self:updateItems(nil, true)
                        end
                    end)
                end
            end,
            on_finish = function(all_ok, results)
                if self._is_closed or self._last_page_ids ~= new_page_ids then return end
                self._cover_batch_running = false
                self._active_batch = nil
                local summary = string.format("%d/%d loaded", success_count, total_covers)
                if all_ok then
                    Probe.done("Cover", action_name, string.format("covers=%d", total_covers), t_batch_start, "200 OK", summary)
                else
                    Probe.done("Cover", action_name, string.format("covers=%d", total_covers), t_batch_start, "PARTIAL", summary)
                end
                if self._is_closed then return end
                if self.page == current_page then
                    UIManager:nextTick(function()
                        if not self._is_closed and self._last_page_ids == new_page_ids then
                            self:updateItems(nil, true)
                        end
                    end)
                end
            end,
        })
    end)
end

function M:_isEmptyHint()
    return H.is_tbl(self.item_table)
        and #self.item_table == 1
        and (self.item_table[1].select_enabled == false or self.item_table[1]._clear_filter == true)
end

function M:_recalculateDimen(no_recalculate_dimen)
    if no_recalculate_dimen then
        self.page_num = self:getPageNumber(#self.item_table)
        if self.page > self.page_num then self.page = self.page_num end
        return
    end
    if not self:_isEmptyHint() then
        local settings = Backend:getSettings()
        local mode = self._shelf_mode or self.display_mode or settings.shelf_layout or "cover"
        if mode == "cover" then
            self.items_per_page = Backend:getDefaultShelfListPageSize({ shelf_layout = "cover" })
        else
            self.items_per_page = settings.items_per_page or Backend:getDefaultShelfListPageSize({ shelf_layout = "list" })
        end
    end
    local page = self.page
    Menu._recalculateDimen(self)
    if not self._grid and not self:_isEmptyHint() and self:_isCoverEnabled() and self.item_dimen and self.perpage and self.perpage > 1 then
        local min_row_h = Screen:scaleBySize(115)
        if self.item_dimen.h < min_row_h then
            local capped = math.max(1, math.floor(self.item_dimen.h * self.perpage / min_row_h))
            if capped < self.items_per_page then
                self.items_per_page = capped
                Menu._recalculateDimen(self)
                self.page = math.min(page, self.page_num)
            end
        end
    end
    if self._grid then
        require("Legado.book_list.Grid").measure(self)
        self.page_num = self:getPageNumber(#self.item_table)
        self.page = math.min(page, self.page_num)
        self:_fitBookRows("grid")
        return
    end
    if self.item_dimen then
        self._cached_cover_h = self.item_dimen.h - 2 * Size.line.medium
        self._cached_cover_w = math.floor(self._cached_cover_h * 2 / 3)
        if self:_isCoverEnabled() then
            self.state_w = self._cached_cover_w + 3 * Size.padding.small
        else
            self.state_w = nil
        end
    end
    if self._shelf_mode then self:_fitBookRows(self._shelf_mode) end
end

local function fitToWidth(RenderText, text, face, max_width, bold)
    if text == "" then return "" end
    if RenderText:getSubTextByWidth(text, face, max_width, true, bold) == text then return text end
    return RenderText:truncateTextByWidth(text, face, max_width, true, bold)
end

function M:_focusedRow()
    if not (self.layout and self.selected and self.selected.y and self.layout[self.selected.y] and self.page and self.perpage) then return nil end
    local focused = self:getFocusItem()
    local index = focused and focused.entry and focused.entry.idx
    if not index then return nil end
    local row = index - (self.page - 1) * self.perpage
    if row >= 1 and row <= self.perpage then return row end
end

function M:_fitBookRows(mode)
    if not (H.is_tbl(self.item_table) and #self.item_table > 0) then return end
    if mode ~= "cover" then
        for _, item in ipairs(self.item_table) do
            if item.book_row and item._list_text then
                item.text = item._list_text
                item.bidi_wrap_func = nil
                item._book_row_fit = nil
            end
        end
        return
    end
    if not (self.item_table[1].book_row and self.item_dimen and self.perpage and self.font_size) then return end
    local two_lines = TextBoxWidget:getFontSizeToFitHeight(self.item_dimen.h - 2 * self.linesize, 2)
    if two_lines < self.font_size then
        self.font_size = math.max(two_lines, 12, self.font_size - 8)
    end
    local RenderText = require("ui/rendertext")
    local face = Font:getFace("smallinfofont", self.font_size)
    local content_w = self.item_dimen.w - 2 * Size.padding.fullscreen - (self.show_cover and self.state_w or 0)
    local first = ((self.page or 1) - 1) * self.perpage + 1
    local last = math.min(#self.item_table, first + self.perpage - 1)
    for idx = first, last do
        local item = self.item_table[idx]
        local row = item and item.book_row
        if row then
            local width = math.max(1, content_w - (item.mandatory and Size.padding.large * 2 or 0))
            local fit_key = width .. "_" .. self.font_size
            if item._book_row_fit ~= fit_key then
                item._book_row_fit = fit_key
                local title = fitToWidth(RenderText, row.title, face, width, true)
                local sub = fitToWidth(RenderText, row.subtitle or "", face, width, false)
                item.text = "\u{FFF1}\u{FFF2}" .. title .. "\u{FFF3}\n" .. sub
            end
            item.bidi_wrap_func = item.bidi_wrap_func or function() return item.text end
        end
    end
end

function M:updateItems(select_number, no_recalculate_dimen)
    if select_number == nil then select_number = self:_focusedRow() end
    local mode = self.display_mode or Backend:getSettings().shelf_layout or "cover"
    local grid = mode == "grid" and not self:_isEmptyHint() and #self.item_table > 0
    local anchor
    if self._shelf_mode and mode ~= self._shelf_mode then
        local focused = self:getFocusItem()
        anchor = focused and focused.entry and focused.entry.idx or (self.page - 1) * self.perpage + 1
        self:resetCoverCheck()
    end
    local recalculate = not no_recalculate_dimen or mode ~= self._shelf_mode or grid ~= self._grid
        or (not grid and not self:_isEmptyHint() and self.items_per_page == nil)
    self._shelf_mode, self._grid, self.show_cover = mode, grid, mode ~= "list"
    if mode == "cover" and not self:_isEmptyHint() and H.is_tbl(self.item_table) and self.item_table[1] and self.item_table[1].book_row then
        self.multilines_forced = true
    end
    if recalculate then
        self:_recalculateDimen()
    elseif self._shelf_mode then
        self:_fitBookRows(self._shelf_mode)
    end
    if anchor and #self.item_table > 0 then
        anchor = math.min(anchor, #self.item_table)
        self.page = self:getPageNumber(anchor)
        self.itemnumber = anchor
    end

    if self:_isCoverEnabled() then
        self:_updateCoverItems()
    elseif H.is_tbl(self.item_table) then
        for _, item in ipairs(self.item_table) do
            if type(item) == "table" and item._is_cover_state then
                freeItemState(item)
            end
        end
    end
    if self._grid then return require("Legado.book_list.Grid").render(self, select_number) end
    return Menu.updateItems(self, select_number, true)
end

function M:onCloseWidget()
    if self._active_batch and self._active_batch.cancel then
        self._active_batch.cancel()
        self._active_batch = nil
    end
    self._is_closed = true
    self._cover_debounce_pending = false
    self._cover_batch_running = false
    self._last_page = nil
    self._last_page_ids = nil
    self._cover_path = {}
    if self._debounce_timer_cancel then
        self._debounce_timer_cancel()
        self._debounce_timer_cancel = nil
    end
    if H.is_tbl(self.item_table) then
        for _, item in ipairs(self.item_table) do
            if type(item) == "table" and item._is_cover_state then
                freeItemState(item)
            end
        end
    end
    Menu.onCloseWidget(self)
end

return M
