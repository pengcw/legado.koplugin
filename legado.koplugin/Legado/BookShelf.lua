local BD = require("ui/bidi")
local CoverMenu = require("Legado.book_list.init")
local Device = require("device")
local Font = require("ui/font")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local NetworkMgr = require("ui/network/manager")
local time = require("ui/time")
local MessageBox = require("Legado/MessageBox")
local Backend = require("Legado/Backend")
local TaskProg = require("Legado.task.Progress")
local H = require("Legado/Helper")
local Icons = require("Legado.res.icons")
local PlgState = require("Legado/PlgState")
local DPadFocus = require("Legado.Helper.DPadFocus")
local TitleBarActions = require("Legado.Helper.TitleBarActions")
local utf8c = require("Legado.Helper.utf8proc")
local util = require("util")

local function parseBookKinds(raw)
    if not (H.is_str(raw) and raw ~= "") then return nil end
    local list, seen = {}, {}
    local normalized = raw:gsub("，", ","):gsub("；", ";")
    for part in normalized:gmatch("[^,;]+") do
        local name = util.trim(part)
        if name ~= "" and not seen[name] then
            seen[name] = true
            list[#list + 1] = name
        end
    end
    return #list > 0 and { list = list, set = seen } or nil
end

local function getShelfSubtitle()
    local name = Backend:getSettings().current_conf_name
    if not H.is_str(name) or name == "default" then name = "" end
    local icon = Backend:_isLocal() and Icons.OCT_DEVICE_DESKTOP or Icons.CLOUD_OUTLINE
    return name ~= "" and (icon .. " " .. name) or icon
end

local function init_book_shelf(parent)
    if parent.book_shelf then
        return parent.book_shelf
    end
    local book_shelf = CoverMenu:new{
        name = "library_view",
        title = "书架",
        subtitle = getShelfSubtitle(),
        with_context_menu = true,
        align_baselines = true,
        covers_fullscreen = true,
        is_borderless = true,
        title_bar_left_icon = "appbar.menu",
        title_bar_fm_style = true,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        close_callback = function() Backend:closeDbManager() end,
        refresh_menu_key = nil,
        parent_ref = parent,
        show_cover = true,
    }
    local subtitle_widget = book_shelf.title_bar and book_shelf.title_bar.subtitle_widget
    if subtitle_widget then
        subtitle_widget.face = Font:getFace("xx_smallinfofont", 16)
        subtitle_widget:free()
        book_shelf.title_bar.title_group:resetLayout()
    end

    if Device:hasKeys() then
        book_shelf.refresh_menu_key = Device:hasKeyboard() and "F5" or "Home"
        book_shelf.key_events.RefreshLibrary = { { book_shelf.refresh_menu_key } }
    end
    DPadFocus.bindKeyboard(book_shelf, "OpenFilter", { { "/" } }, function(self)
        if self.openFilterDialog then self:openFilterDialog() end
    end)
    DPadFocus.bindMenuToggle(book_shelf, { remember_x = true })
    DPadFocus.bindRightHoldOrMove(book_shelf, CoverMenu.onRight)
    DPadFocus.bindBackClearFilter(book_shelf, function(self)
        return (self._filter_query or "") ~= "" or (self._filter_kind or "") ~= ""
    end, function(self)
        self._filter_query = ""
        self._filter_kind = nil
        self.page = 1
        self:refreshItems()
    end)

    function book_shelf:onLeftButtonTap()
        local dimen
        if self.title_bar and self.title_bar.left_button and self.title_bar.left_button.image then
            dimen = self.title_bar.left_button.image.dimen
        end
        parent:openMenu(dimen)
    end

    function book_shelf:refreshSubtitle(matched, total)
        local subtitle = getShelfSubtitle()
        local parts = {}
        if self._filter_kind and self._filter_kind ~= "" then
            parts[#parts + 1] = "分类：" .. self._filter_kind
        end
        if self._filter_query and self._filter_query ~= "" then
            parts[#parts + 1] = "筛选：" .. self._filter_query
        end
        if #parts > 0 then
            local count_str = (matched ~= nil and total ~= nil) and string.format(" (%d/%d)", matched, total) or ""
            subtitle = subtitle .. " · " .. table.concat(parts, " · ") .. count_str
        end
        if self.subtitle == subtitle then return end
        self.subtitle = subtitle
        if self.title_bar then
            self.title_bar:setSubTitle(subtitle)
        end
    end

    function book_shelf:updateTitleBarActions(total_books)
        if total_books ~= nil then self._total_books = total_books end
        total_books = self._total_books or 0
        local is_local = Backend:_isLocal() == true
        local has_filter = (self._filter_query or "") ~= "" or (self._filter_kind or "") ~= ""
        local show_filter = total_books > 10 or has_filter
        local cur_layout = (Backend:getSettings() or {}).shelf_layout or "cover"
        local key = (is_local and "1" or "0") .. (show_filter and "1" or "0") .. (has_filter and "1" or "0") .. cur_layout
        if self._tb_action_key == key then return end
        self._tb_action_key = key

        local actions = {}
        if show_filter then
            actions[#actions + 1] = {
                id = "filter",
                svg = "filter.svg",
                icon = "appbar.search",
                callback = function() self:openFilterDialog() end,
            }
        end
        if has_filter then
            actions[#actions + 1] = {
                id = "clear",
                svg = "clear.svg",
                text = "清除",
                callback = function()
                    self._filter_query = ""
                    self._filter_kind = nil
                    self.page = 1
                    self:refreshItems()
                end,
            }
        end
        local next_map = {
            list = { id = "cover", svg = "layout_cover.svg" },
            cover = { id = "grid", svg = "layout.svg" },
            grid = { id = "list", svg = "layout_list.svg" },
        }
        local next_layout = next_map[cur_layout] or next_map.cover
        actions[#actions + 1] = {
            id = "layout",
            svg = next_layout.svg,
            icon = "appbar.pageview",
            callback = function()
                local settings = util.tableDeepCopy(Backend:getSettings())
                settings.shelf_layout = next_layout.id
                Backend:HandleResponse(Backend:saveSettings(settings), function()
                    self:updateTitleBarActions()
                    self:updateItems()
                end, function(err)
                    MessageBox:error("设置失败：", err)
                end)
            end,
            hold_callback = function() self:openLayoutDialog() end,
        }
        if not is_local and not has_filter then
            actions[#actions + 1] = {
                id = "refresh",
                icon = "cre.render.reload",
                callback = function() self:onRefreshLibrary() end,
            }
        end
        TitleBarActions.apply(self, actions, true)
    end

    function book_shelf:openLayoutDialog()
        local current = Backend:getSettings().shelf_layout or "cover"
        local dialog
        local modes = {
            { id = "list", label = "列表" },
            { id = "cover", label = "封面列表" },
            { id = "grid", label = "网格" },
        }
        local row = {}
        for _, m in ipairs(modes) do
            local selected = m.id == current
            row[#row + 1] = {
                text = (selected and "✓ " or "") .. m.label,
                font_bold = selected or nil,
                callback = function()
                    UIManager:close(dialog)
                    if selected then return end
                    local settings = util.tableDeepCopy(Backend:getSettings())
                    settings.shelf_layout = m.id
                    Backend:HandleResponse(Backend:saveSettings(settings), function()
                        self:updateTitleBarActions()
                        self:updateItems()
                    end, function(err)
                        MessageBox:error("设置失败：", err)
                    end)
                end,
            }
        end
        dialog = require("ui/widget/buttondialog"):new{
            title = "书架显示模式",
            buttons = { row },
        }
        UIManager:show(dialog)
    end

    function book_shelf:openKeywordFilterDialog()
        MessageBox:input("请输入书名、作者、分类或书源名称：", function(query)
            if query == nil then return end
            self._filter_query = util.trim(query)
            self.page = 1
            self:refreshItems()
        end, {
            title = "筛选书架",
            input_hint = "书名、作者、分类或书源",
            input = self._filter_query or "",
        })
    end

    function book_shelf:openFilterDialog()
        local books = Backend:getBookShelfCache()
        if not (H.is_tbl(books) and #books > 0) then
            return self:openKeywordFilterDialog()
        end
        local kind_counts = {}
        for _, b in ipairs(books) do
            local parsed = parseBookKinds(b.kind)
            if parsed then
                for _, k in ipairs(parsed.list) do
                    kind_counts[k] = (kind_counts[k] or 0) + 1
                end
            end
        end
        local kind_list = {}
        for name, count in pairs(kind_counts) do
            kind_list[#kind_list + 1] = { name = name, count = count }
        end
        if #kind_list == 0 then
            return self:openKeywordFilterDialog()
        end
        table.sort(kind_list, function(a, b)
            if a.count ~= b.count then return a.count > b.count end
            return a.name < b.name
        end)

        local dialog
        local rows = {{{
            text = Icons.FA_SEARCH .. " 关键词筛选" .. ((self._filter_query or "") ~= "" and ("：" .. self._filter_query) or ""),
            callback = function()
                UIManager:close(dialog)
                self:openKeywordFilterDialog()
            end,
        }}}
        local entries = {{ name = nil, label = string.format("全部分类 (%d)", #books) }}
        for _, k in ipairs(kind_list) do
            entries[#entries + 1] = { name = k.name, label = string.format("%s (%d)", k.name, k.count) }
        end
        local row, columns = nil, nil
        for _, entry in ipairs(entries) do
            local selected = entry.name == self._filter_kind
            local text = (selected and "✓ " or "") .. entry.label
            local length = utf8c.len(text)
            local count = length > 14 and 1 or (length > 7 and 2 or 4)
            if not row or columns ~= count or #row == count then
                row, columns = {}, count
                rows[#rows + 1] = row
            end
            row[#row + 1] = {
                text = text,
                font_bold = selected or nil,
                avoid_text_truncation = true,
                callback = function()
                    UIManager:close(dialog)
                    if not selected then
                        self._filter_kind = entry.name
                        self.page = 1
                        self:refreshItems()
                    end
                end,
            }
        end
        dialog = require("Legado/Helper/BottomSheetDialog"):new{
            title = "筛选书架",
            buttons = rows,
        }
        UIManager:show(dialog)
    end

    function book_shelf:onFocusRight()
        local row = self.layout and self.selected and self.layout[self.selected.y]
        if self._grid or (row and #row > 1) then return self:onFocusMove({ 1, 0 }) end
        local focused_widget = CoverMenu.getFocusItem(self)
        if focused_widget then
            local point = focused_widget.dimen:copy()
            point.x = point.x + point.w
            point.y = point.y + point.h / 2
            point.w = 0
            point.h = 0
            UIManager:sendEvent(Event:new("Gesture", {
                ges = "tap",
                pos = point
            }))
            return true
        end
    end

    function book_shelf:onSwipe(arg, ges_ev)
        local direction = BD.flipDirectionIfMirroredUILayout(ges_ev.direction)
        if direction == "south" then
            if NetworkMgr:isConnected() then
                UIManager:nextTick(function()
                    if not self._is_closed and UIManager:isWidgetShown(self) then
                        self:onRefreshLibrary()
                    end
                end)
            else
                NetworkMgr:runWhenConnected(function()
                    if not self._is_closed and UIManager:isWidgetShown(self) then
                        self:onRefreshLibrary()
                    end
                end)
            end
            return
        end
        CoverMenu.onSwipe(self, arg, ges_ev)
    end

    function book_shelf:refreshItems(no_recalculate_dimen)
        local books_cache_data = Backend:getBookShelfCache()
        local total_books = H.is_tbl(books_cache_data) and #books_cache_data or 0
        self:updateTitleBarActions(total_books)
        local query = self._filter_query or ""
        local kind = self._filter_kind
        if H.is_tbl(books_cache_data) and #books_cache_data > 0 then
            local list = books_cache_data
            if query ~= "" or kind then
                local needle = string.lower(query)
                list = {}
                for _, b in ipairs(books_cache_data) do
                    local parsed = kind and parseBookKinds(b.kind) or nil
                    local kind_ok = (not kind) or (parsed and parsed.set[kind] == true)
                    if kind_ok then
                        local matched = needle == ""
                            or (H.is_str(b.name) and string.find(string.lower(b.name), needle, 1, true))
                            or (H.is_str(b.author) and string.find(string.lower(b.author), needle, 1, true))
                            or (H.is_str(b.kind) and string.find(string.lower(b.kind), needle, 1, true))
                            or (H.is_str(b.originName) and string.find(string.lower(b.originName), needle, 1, true))
                        if matched then list[#list + 1] = b end
                    end
                end
            end
            self:refreshSubtitle(#list, #books_cache_data)
            if #list > 0 then
                self.item_table = self:generateItemTableFromMangas(list)
                self.multilines_show_more_text = false
                self.items_per_page = nil
            else
                self.item_table = {{
                    text = "没有匹配的书籍 · 点击清除筛选",
                    dim = true,
                    _clear_filter = true,
                }}
                self.multilines_show_more_text = true
                self.items_per_page = 1
            end
        else
            self:refreshSubtitle()
            self.item_table = self:generateEmptyViewItemTable()
            self.multilines_show_more_text = true
            self.items_per_page = 1
        end
        self:updateItems(nil, no_recalculate_dimen)
    end

    function book_shelf:onPrimaryMenuChoice(item)
        if item._clear_filter then
            self._filter_query = ""
            self._filter_kind = nil
            self.page = 1
            self:refreshItems()
            return
        end
        if not item.cache_id then
            require("Legado/SearchExplore").open(function()
                self:onRefreshLibrary()
            end, { open_search = true })
            return
        end

        local bookinfo = Backend:getBookInfoCache(item.cache_id)
        PlgState:currentSelectedBook(item)

        if not (H.is_tbl(bookinfo) and bookinfo.cache_id) then
            return MessageBox:error("书籍信息查询出错")
        end

        local onReturnCallBack = function()
            self:show_view()
            self:refreshItems(true)
        end

        PlgState._entry_path = nil
        PlgState:entrySource("bookshelf")
        self.parent_ref:refreshBookTocWidget(bookinfo, onReturnCallBack, true)
        self:onClose()

        UIManager:nextTick(function()
            Backend:autoPinToTop(bookinfo.cache_id, bookinfo.sortOrder)
            if Backend:getSettings().chapter_mode == false then
                self.parent_ref:addBkShortcut(bookinfo)
            end
        end)
    end

    function book_shelf:onRefreshLibrary()
        if self._is_closed or not UIManager:isWidgetShown(self) then return end
        local is_local = Backend:_isLocal()
        TaskProg.loading({
            text = is_local and "正在刷新书架…" or "Refreshing Library ",
            key = "refresh_library",
            dismissable = true,
            async = not is_local,
            runnable = function()
                return Backend:refreshLibraryCache(PlgState.ui_refresh_time)
            end,
            callback = function(ok, result)
                if self._is_closed then return end
                if ok == true then
                    Backend:HandleResponse(result, function()
                        MessageBox:notice(is_local and '刷新成功' or '同步成功')
                        if UIManager:isWidgetShown(self) then
                            self:refreshItems()
                        end
                        PlgState.ui_refresh_time = time.now()
                        if not is_local then
                            Backend:BookSourcesAndRulesAsync()
                        end
                    end, function(err_msg)
                        pcall(function() Backend:onServiceError(err_msg) end)
                        MessageBox:notice(tostring(err_msg) or (is_local and '刷新失败' or '同步失败'))
                    end)
                end
            end,
        })
    end

    function book_shelf:onCloseWidget()
        self._filter_query = nil
        self._filter_kind = nil
        self._tb_action_key = nil
        CoverMenu.onCloseWidget(self)
    end

    function book_shelf:onMenuHold(item)
        if not item.cache_id then
            self.parent_ref:openSearchBooksDialog()
            return
        end
        local bookinfo = Backend:getBookInfoCache(item.cache_id)
        if not (H.is_tbl(bookinfo) and bookinfo.cache_id) then return end

        local pin_top_text = (H.is_num(bookinfo.sortOrder) and bookinfo.sortOrder > 0) and '置顶' or '取消置顶'
        local BookDetailsDialog = require("Legado/BookDetailsDialog")
        local dialog = BookDetailsDialog:new{
            bookinfo = bookinfo,
            has_reload_btn = true,
            reload_btn_position = 2,
            buttons = {
                {
                    text = pin_top_text,
                    callback = function()
                        Backend:manuallyPinToTop(item.cache_id, bookinfo.sortOrder)
                        self:refreshItems(true)
                    end,
                }, {
                    text = "删除",
                    callback = function()
                        MessageBox:confirm(string.format(
                            "是否从书架删除 <<%s>>？\r\n删除后关联记录会隐藏，重新添加可恢复",
                            bookinfo.name), function(result)
                            if result then
                                TaskProg.loading({
                                    text = "删除中...",
                                    async = not Backend:_isLocal(),
                                    runnable = function()
                                        local response = Backend:deleteBook(bookinfo)
                                        if response.type ~= "SUCCESS" then return response end
                                        return Backend:refreshLibraryCache()
                                    end,
                                    callback = function(state, response)
                                        if state == true then
                                            Backend:HandleResponse(response, function()
                                                MessageBox:notice("删除成功")
                                                self:refreshItems(true)
                                            end, function(err_msg)
                                                MessageBox:error('删除失败：', err_msg)
                                            end)
                                        end
                                    end,
                                })
                            end
                        end, { ok_text = "删除", cancel_text = "取消" })
                    end,
                },
            }
        }
        UIManager:show(dialog)
    end

    function book_shelf:onMenuSelect(entry, pos)
        if entry.select_enabled == false then return true end
        local selected_context_menu = pos ~= nil and pos.x > 0.8
        if selected_context_menu then
            self:onMenuHold(entry, pos)
        else
            self:onPrimaryMenuChoice(entry, pos)
        end
        return true
    end

    function book_shelf:generateEmptyViewItemTable()
        local hint = (self.refresh_menu_key and not Device:isTouchDevice())
            and string.format("press the %s button", self.refresh_menu_key)
            or "swiping down"
        return {{
            text = string.format("No books found. Try %s to refresh.", hint),
            dim = true,
            select_enabled = false,
        }}
    end

    function book_shelf:generateItemTableFromMangas(books)
        local item_table = {}
        for _, bookinfo in ipairs(books) do
            local name = bookinfo.name or "未命名书籍"
            local author = (H.is_str(bookinfo.author) and bookinfo.author ~= "") and bookinfo.author or "未知作者"
            local origin = H.is_str(bookinfo.originName) and bookinfo.originName or ""
            local list_text = ("\u{FFF1}\u{FFF2}%s\u{FFF3} (%s)[%s]"):format(name, author, origin)
            local sub = origin ~= "" and (author .. " · [" .. origin .. "]") or author
            table.insert(item_table, {
                cache_id = bookinfo.cache_id,
                book_title = name,
                book_author = author,
                text = list_text,
                _list_text = list_text,
                book_row = { title = name, subtitle = sub },
                mandatory = Icons.FA_ELLIPSIS_VERTICAL,
            })
        end
        return item_table
    end

    function book_shelf:show_view()
        UIManager:show(self)
    end

    parent.book_shelf = book_shelf
    return book_shelf
end

return init_book_shelf