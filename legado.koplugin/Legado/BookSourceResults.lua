local UIManager = require("ui/uimanager")
local CenterContainer = require("ui/widget/container/centercontainer")
local Menu = require("ui/widget/menu")
local Device = require("device")
local util = require("util")
local BD = require("ui/bidi")
local Screen = Device.screen

local Icons = require("Legado.res.icons")
local Backend = require("Legado/Backend")
local LocalExtension = require("Legado.LocalExtension")
local MessageBox = require("Legado/MessageBox")
local H = require("Legado/Helper")
local TaskProg = require("Legado.task.Progress")
local PlgState = require("Legado/PlgState")
local logger = require("logger")
local utf8c = require("Legado.Helper.utf8proc")
local Probe = require("Legado.Helper.Probe")

local M = {
    results = {},
    bookinfo = nil,
    call_mode = nil,

    last_index = nil,
    has_more_api_results = nil,

    on_success_callback = nil,
    results_menu = nil,

    width = nil,
    height = nil,
    items_font_size = nil,
}

function M:init()
    self.width = math.floor(Screen:getWidth() * 0.9)
    self.height = math.floor(Screen:getHeight() * 0.9)
    self.items_font_size = Menu.getItemFontSize(8)
end

function M:getApiMoreRresults()
    if self.is_loading then return end
    if not self.has_more_api_results then return end
    if self.call_mode == "CHANGE_SOURCE" then
        self:handleAvailableBookSource(self.bookinfo, true)
    end
end

function M:onMenuGotoPage(menu_self, new_page)
    Menu.onGotoPage(menu_self, new_page)
    local is_last_page = new_page == menu_self.page_num
    if is_last_page and self.has_more_api_results and not self.is_loading and self.last_index ~= nil then
        UIManager:nextTick(function()
            self:getApiMoreRresults()
        end)
    end
    return true
end

function M:menuCenterShow(menuObj)
    local menu_container = CenterContainer:new{
        dimen = Screen:getSize(),
        menuObj
    }
    menuObj.show_parent = menu_container
    UIManager:show(menu_container)
    return menu_container
end

function M:createMenu(opts)
    opts = opts or {}
    local disable_close_gestures = opts.disable_close_gestures ~= false
    local menu_class = opts.menu_class or Menu
    local menu = menu_class:new{
        is_enable_shortcut = false,
        fullscreen = true,
        covers_fullscreen = true,
        items_font_size = self.items_font_size,
        width = self.width,
        height = self.height,
        name = opts.name,
        title = opts.title,
        subtitle = opts.subtitle,
        item_table = opts.item_table,
        items_per_page = opts.items_per_page,
        onMenuSelect = opts.onMenuSelect,
        close_callback = opts.close_callback,
        title_bar_left_icon = opts.title_bar_left_icon,
    }
    if H.is_func(opts.onLeftButtonTap) then
        menu.onLeftButtonTap = opts.onLeftButtonTap
    end
    if disable_close_gestures then
        menu.onTapCloseAllMenus = function(self_m, _, ges_ev)
            if ges_ev.pos:notIntersectWith(self_m.dimen) then
                return true
            end
        end
        menu.onSwipe = function(self_m, arg, ges_ev)
            local direction = BD.flipDirectionIfMirroredUILayout(ges_ev.direction)
            if direction == "south" then
                return true
            end
            return Menu.onSwipe(self_m, arg, ges_ev)
        end
    end
    return menu
end

function M:refreshItems(no_recalculate_dimen, append_data)
    if self.results_menu then
        self.results_menu.item_table = self:generateItemTableFromResults(append_data)
        self.results_menu:updateItems(nil, no_recalculate_dimen)
    end
end

function M:updateMenuTitle(new_title)
    if not (self.results_menu and UIManager:isWidgetShown(self.results_menu._container)) then
        return
    end
    self.results_menu.title = new_title
    if self.results_menu.title_bar then
        self.results_menu.title_bar:setTitle(new_title)
        UIManager:setDirty(self.results_menu._container or self.results_menu, "ui")
    end
    self.results_menu:updateItems()
end

local function truncate_utf8(s, n)
    if type(s) ~= "string" or utf8c.len(s) <= n then return s end
    return utf8c.sub(s, 1, n)
end

local function is_cancel_message(msg)
    return msg == "已取消" or msg == "user_cancelled" or msg == "cancelled"
        or (type(msg) == "string" and msg:lower():find("cancel", 1, true) ~= nil)
end

function M:updateBatchState(mode, success, has_more, msg)
    local is_normal_end = msg == "没有更多了"
    if is_normal_end then has_more = nil end
    self.has_more_api_results = has_more
    local done, aborted = '换源', '换源中止'
    if not has_more and (success or is_normal_end) then
        self:updateMenuTitle(done)
    elseif has_more then
        self:updateMenuTitle(done .. '（还有更多）')
    else
        local err = tostring(msg or '')
        local head = truncate_utf8(err, 20)
        logger.warn("[BookSourceResults] " .. aborted .. ": " .. err)
        self:updateMenuTitle(aborted .. ' (' .. (err ~= head and head .. '…' or head) .. ')')
    end
    return has_more
end

function M:attachCancelToMenu(cancel_func)
    if not self.results_menu then return end
    local orig_close = self.results_menu.close_callback
    self.results_menu.close_callback = function()
        self:hideLoadingSpinner()
        if H.is_func(cancel_func) then cancel_func() end
        if orig_close then orig_close() end
    end
end

function M:showLoadingSpinner(message)
    self:hideLoadingSpinner()
    local Progress = require("Legado.task.Progress")
    self._loading_spinner = Progress.showSpinner(message or "加载中", {
        show_icon = false,
        dismissable = true,
    })
end

function M:hideLoadingSpinner()
    if self._loading_spinner then
        if type(self._loading_spinner.close) == "function" then
            self._loading_spinner:close()
        end
        self._loading_spinner = nil
    end
end

function M:withLoading(label, task_func, on_success, on_error, on_abort)
    on_success = H.is_func(on_success) and on_success or function() end
    on_error = H.is_func(on_error) and on_error or function() end
    TaskProg.loading({
        text = label,
        runnable = task_func,
        callback = function(state, response)
            if state == true then
                Backend:HandleResponse(response, on_success, on_error)
            elseif H.is_func(on_abort) then
                on_abort(response)
            end
        end,
        silent_cancel = true,
        async = not Backend:_isLocal(),
    })
end

function M:modifySuccessCallback(is_close_menu)
    if H.is_func(self.on_success_callback) then
        UIManager:nextTick(function()
            self.on_success_callback()
        end)
    end
    return is_close_menu and self:onCloseMenu()
end

function M:onCloseMenu()
    self._available_source_request_id = (self._available_source_request_id or 0) + 1
    self._available_source_cancel = nil
    self.results = nil
    self.bookinfo = nil
    self.last_index = nil
    self.is_loading = nil

    if self.results_menu and self.results_menu._container then
        UIManager:close(self.results_menu._container)
        self.results_menu._container = nil
    end
end

function M:createBookSourceMenu(option)
    local title = option.title
    local subtitle = option.subtitle

    local results_menu = self:createMenu{
        name = "book_search_results",
        menu_class = Menu,
        title = title or "Search results",
        subtitle = subtitle,
        onMenuSelect = function(_, item)
            local source_index = item and item.source_index
            if not H.is_num(source_index) then return true end

            if source_index > 0 and H.is_tbl(self.results) then
                local bookinfo = self.results[source_index]
                self:showBookInfo(bookinfo)
            elseif source_index == 0 then
                self:getApiMoreRresults()
            end
            return true
        end,
        close_callback = function()
            self:onCloseMenu()
        end
    }

    if Device:hasDPad() then
        results_menu.key_events.FocusRight = nil
        results_menu.key_events.Right = {{ "Right" }}
        results_menu.onRight = function(menu_self)
            local row = menu_self.layout and menu_self.selected and menu_self.layout[menu_self.selected.y]
            if menu_self._grid or (row and #row > 1) then return menu_self:onFocusMove({ 1, 0 }) end
            return Menu.onRight(menu_self)
        end
    end

    results_menu.onGotoPage = function(menu_self, new_page)
        return self:onMenuGotoPage(menu_self, new_page)
    end

    results_menu.onMenuHold = results_menu.onMenuSelect

    self.results_menu = results_menu
    self.results_menu._container = self:menuCenterShow(results_menu)

    if option.show_parent then
        self.results_menu._container.show_parent = option.show_parent
    end

    self:refreshItems()

    return results_menu
end

function M:generateItemTableFromResults(append_data)
    local item_table = {}
    self.results = self.results or {}

    if H.is_tbl(append_data) then
        for _, v in ipairs(append_data) do
            table.insert(self.results, v)
        end
    end

    for source_index = 1, #self.results do
        local new_bookinfo = self.results[source_index]
        local item = {
            text = string.format("%s (%s)[%s]", new_bookinfo.name, new_bookinfo.author or "", new_bookinfo.originName or ""),
            source_index = source_index,
        }
        item_table[#item_table+1] = item
    end

    if self.has_more_api_results == true then
        table.insert(item_table, {
            source_index = 0,
            text = Icons.FA_ARROW_DOWN .. " 加载更多"
        })
    end

    return item_table
end

function M:changeSourceDialog(bookinfo, onReturnCallback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl)) then
        return MessageBox:error('参数错误')
    end

    self:init()

    self.bookinfo = bookinfo
    self.call_mode = "CHANGE_SOURCE"
    self.on_success_callback = onReturnCallback

    return self:handleAvailableBookSource(bookinfo)
end

function M:showBookInfo(bookinfo)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and bookinfo.name ~= "") then
        return MessageBox:error("书籍信息错误")
    end

    local BookDetailsDialog = require("Legado/BookDetailsDialog")
    local dialog
    dialog = BookDetailsDialog:new{
        bookinfo = bookinfo,
        buttons = {
            {
                text = "预览",
                keep_open = true,
                callback = function()
                    UIManager:nextTick(function()
                        require("Legado/BookPreview").open(bookinfo, {
                            action_text = "换源",
                            on_add_to_shelf = function(close_preview)
                                if close_preview then close_preview() end
                                if dialog then UIManager:close(dialog) end
                                self:changeBookSource(bookinfo)
                            end,
                        })
                    end)
                end,
            },
            {
                text = "换源",
                callback = function()
                    self:changeBookSource(bookinfo)
                end,
            },
        },
    }
    UIManager:show(dialog)
end

function M:searchBookDialog(onReturnCallback, def_input)
    if not Backend:canUseBookDiscovery() then
        return MessageBox:notice("本地接管解析模式下不支持添加书籍、搜索和探索")
    end
    return require("Legado/SearchExplore").open(onReturnCallback, {
        open_search = true,
        search_input = def_input,
    })
end

function M:handleAvailableBookSource(bookinfo, is_more_call)
    if is_more_call and self.is_loading then return end

    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl)) then
        return MessageBox:error('参数错误')
    end

    self._available_source_request_id = (self._available_source_request_id or 0) + 1
    local request_id = self._available_source_request_id
    local previous_cancel = self._available_source_cancel
    self._available_source_cancel = nil
    if H.is_func(previous_cancel) then previous_cancel() end

    self.call_mode = "CHANGE_SOURCE"
    self.bookinfo = bookinfo
    self.is_loading = true
    if not is_more_call then
        self.results = {}
        self.last_index = -1
        self.has_more_api_results = nil
    else
        self.last_index = (self.last_index ~= nil and self.last_index >= 0) and self.last_index or -1
    end

    local options = {
        book_url = bookinfo.bookUrl,
        name = bookinfo.name,
        author = bookinfo.author,
        last_index = is_more_call and self.last_index,
        search_size = 8,
    }

    self:showLoadingSpinner(string.format("搜索[%s]可用书源", bookinfo.name))
    local t_source_start = Probe.start("Source", "检索可用书源", bookinfo.name, string.format("(author: %s, origin: %s, is_more: %s)", tostring(bookinfo.author or "-"), tostring(bookinfo.origin or bookinfo.originName or "-"), tostring(is_more_call or false)))
    if not is_more_call then
        self:createBookSourceMenu({
            title = '正在查找书源…',
            subtitle = string.format("%s (%s)", bookinfo.name,
                (H.is_str(bookinfo.author) and bookinfo.author ~= "") and bookinfo.author or "未知作者"),
        })
    else
        self:updateMenuTitle('正在查找书源…')
    end
    UIManager:forceRePaint()

    local cancel_func
    local finished = false

    cancel_func = Backend:getAvailableBookSource(options, function(success, data, msg, last_index)
        if request_id ~= self._available_source_request_id then return end
        finished = true
        self.is_loading = false
        if self._available_source_cancel == cancel_func then self._available_source_cancel = nil end
        cancel_func = nil
        self:hideLoadingSpinner()

        local Error = require("Legado.Helper.Error")
        local clean_msg = msg ~= nil and Error.extract_message(msg)
            or (not success and Error.extract_message(data) or nil)
        if not success then
            if is_cancel_message(clean_msg) then
                Probe.retry("Source", "检索可用书源取消", bookinfo.name, t_source_start, clean_msg or "cancelled")
                return
            end
            self:updateBatchState("CHANGE_SOURCE", false, nil, clean_msg or "加载失败")
            Probe.fail("Source", "检索可用书源", bookinfo.name, t_source_start, clean_msg or "加载失败")
            return MessageBox:error(clean_msg or '加载失败')
        end
        if not (H.is_tbl(data) and H.is_tbl(data.list)) then
            Probe.fail("Source", "检索可用书源", bookinfo.name, t_source_start, "返回书源数据结构异常")
            return MessageBox:notice('返回书源错误')
        end
        if #data.list == 0 and not is_more_call then
            if data.partial then
                self:updateBatchState("CHANGE_SOURCE", true, nil, clean_msg)
                self:updateMenuTitle("换源（部分结果）")
                Probe.done("Source", "检索可用书源", bookinfo.name, t_source_start, "206 PARTIAL", "0 sources", clean_msg)
                return MessageBox:notice(clean_msg and ("当前范围未找到可用源；" .. clean_msg)
                    or "仅搜索部分书源，未找到可用源")
            end
            Probe.done("Source", "检索可用书源", bookinfo.name, t_source_start, "404 NOT_FOUND", "0 sources")
            return MessageBox:error('没有找到可用源')
        end

        local has_more
        if H.is_num(last_index) and last_index >= 0 and self.last_index ~= last_index then
            self.last_index = last_index
            has_more = true
        end

        if is_more_call ~= true then
            self.results = data.list
        else
            for _, item in ipairs(data.list) do
                table.insert(self.results, item)
            end
        end
        self:updateBatchState("CHANGE_SOURCE", true, has_more, clean_msg or data)
        if data.partial then self:updateMenuTitle("换源（部分结果）") end
        Probe.done("Source", "检索可用书源", bookinfo.name, t_source_start,
            data.partial and "206 PARTIAL" or "200 OK",
            string.format("%d sources", #(self.results or {})),
            data.partial and tostring(clean_msg or "搜索范围受限") or string.format("has_more=%s", tostring(has_more or false)))
        if self.results_menu and UIManager:isWidgetShown(self.results_menu._container) then
            self:refreshItems(false)
        end
    end, function(chunk)
        if request_id ~= self._available_source_request_id then return end
        self:hideLoadingSpinner()
        if self.results_menu and UIManager:isWidgetShown(self.results_menu._container) then
            self:refreshItems(false, chunk)
        end
        Probe.event("Source", "书源分片推流", string.format("chunk_size=%d total=%d", #(chunk or {}), #(self.results or {})))
    end)

    if not finished then self._available_source_cancel = cancel_func end
    self:attachCancelToMenu(function()
        if request_id == self._available_source_request_id then
            self._available_source_request_id = request_id + 1
            self._available_source_cancel = nil
        end
        if H.is_func(cancel_func) then cancel_func() end
    end)
end

function M:autoChangeSource(bookinfo, _)
    if not H.is_tbl(bookinfo) or not H.is_str(bookinfo.bookUrl) then
        return MessageBox:error('参数错误')
    end
    local t_auto_start = Probe.start("Source", "自动换源", bookinfo.name, string.format("(origin: %s)", tostring(bookinfo.origin or bookinfo.originName or "-")))
    self:withLoading("正在换源 ", function()
        return Backend:autoChangeBookSource(bookinfo)
    end, function()
        Probe.done("Source", "自动换源", bookinfo.name, t_auto_start, "200 OK")
        MessageBox:notice('更换成功')
        self:modifySuccessCallback(true)
    end, function(err_msg)
        Probe.fail("Source", "自动换源", bookinfo.name, t_auto_start, tostring(err_msg))
        MessageBox:error(err_msg or '操作失败')
    end)
end

local TitleBarActions = require("Legado.Helper.TitleBarActions")
local DPadFocus = require("Legado.Helper.DPadFocus")

local function parseSourceGroups(raw)
    if not (H.is_str(raw) and raw ~= "") then return nil end
    local groups = {}
    local seen = {}
    local normalized = raw:gsub("，", ","):gsub("；", ";")
    for part in normalized:gmatch("[^,;]+") do
        local name = util.trim(part)
        if name ~= "" and not seen[name] then
            seen[name] = true
            groups[#groups + 1] = name
        end
    end
    return #groups > 0 and { list = groups, set = seen } or nil
end

function M:selectBookSource(selectCallback, options)
    options = options or {}
    self:init()
    self:withLoading(options.loading_text or "获取源列表 ", function()
        return Backend:getBookSourcesSnapshot()
    end, function(data)
        if not H.is_tbl(data) then
            return MessageBox:notice('返回源数据错误')
        end
        local started, sync_err = Backend:BookSourcesAndRulesAsync(nil, true)
        if #data == 0 then
            if started == true or sync_err == "书源正在同步" then
                return MessageBox:notice('书源同步中，请稍后重试')
            end
            return MessageBox:error(options.empty_text or '没有可用源')
        end

        local source_list_menu_table = {}
        local source_list_container
        local with_explore_url = options.explore_only == true or self.call_mode == "EXPLORE"
        local group_counts = {}

        for _, v in ipairs(data) do
            if H.is_tbl(v) and H.is_str(v.bookSourceName) and H.is_str(v.bookSourceUrl) and (not v.enabled or v.enabled == true) then
                if with_explore_url and (v.enabledExplore == false
                        or not H.is_str(v.exploreUrl) or v.exploreUrl:match("^%s*$")
                        or v.exploreUrl:match("^%s*%[%s*%]%s*$")) then
                    goto continue
                end
                local parsed_groups = parseSourceGroups(v.bookSourceGroup)
                if parsed_groups then
                    for _, g in ipairs(parsed_groups.list) do
                        group_counts[g] = (group_counts[g] or 0) + 1
                    end
                end
                local group = (H.is_str(v.bookSourceGroup) and v.bookSourceGroup ~= "") and string.format(" [%s]", v.bookSourceGroup) or ""
                local login_tag = (options.sort_has_login and v.hasLogin) and " [登录]" or ""
                table.insert(source_list_menu_table, {
                    text = string.format("%s%s%s", v.bookSourceName, group, login_tag),
                    url = v.bookSourceUrl,
                    name = v.bookSourceName,
                    bookSourceUrl = v.bookSourceUrl,
                    bookSourceName = v.bookSourceName,
                    bookSourceGroup = H.is_str(v.bookSourceGroup) and v.bookSourceGroup or nil,
                    _group_set = parsed_groups and parsed_groups.set or nil,
                    hasLogin = v.hasLogin and true or false,
                    _orig_idx = #source_list_menu_table + 1,
                })
                ::continue::
            end
        end

        if options.sort_has_login then
            table.sort(source_list_menu_table, function(a, b)
                local a_login = a.hasLogin and 1 or 0
                local b_login = b.hasLogin and 1 or 0
                if a_login ~= b_login then
                    return a_login > b_login
                end
                return (a._orig_idx or 0) < (b._orig_idx or 0)
            end)
        end

        if #source_list_menu_table == 0 and with_explore_url then
            return MessageBox:notice("没有找到支持探索功能的书源")
        end

        local group_list = {}
        for name, count in pairs(group_counts) do
            group_list[#group_list + 1] = { name = name, count = count }
        end
        table.sort(group_list, function(a, b)
            if a.count ~= b.count then return a.count > b.count end
            return a.name < b.name
        end)

        local all_source_items = source_list_menu_table
        local total_count = #all_source_items
        local base_subtitle = options.subtitle or "点击选择书源"
        local active_query = ""
        local active_group = nil
        local source_list_menu
        local updateToolbar
        local multi_select = options.multi_select == true
        local selected_map, selected_count = {}, 0
        if multi_select then
            local init_set = {}
            for _, u in ipairs(options.selected_urls or {}) do
                if H.is_str(u) and u ~= "" then init_set[u] = true end
            end
            for _, item in ipairs(all_source_items) do
                item._raw_text = item.text
                if init_set[item.url] then
                    selected_map[item.url] = true
                    selected_count = selected_count + 1
                end
                item.text = (selected_map[item.url] and "☑ " or "☐ ") .. item._raw_text
            end
        end
        local function selectedItems()
            local list = {}
            for _, item in ipairs(all_source_items) do
                if selected_map[item.url] then list[#list + 1] = item end
            end
            return list
        end
        local function withAllRow(items)
            if not multi_select then return items end
            local out = {{
                text = (selected_count == 0 and "✓ " or "") .. "全部书源（清空勾选）",
                _is_all_sources = true,
            }}
            for _, it in ipairs(items) do
                if selected_map[it.url] then out[#out + 1] = it end
            end
            for _, it in ipairs(items) do
                if not selected_map[it.url] then out[#out + 1] = it end
            end
            return out
        end

        local function buildSubtitle(matched_count)
            local parts = {}
            if active_group then
                parts[#parts + 1] = "分组：" .. active_group
            end
            if active_query ~= "" then
                parts[#parts + 1] = "筛选：" .. active_query
            end
            if #parts == 0 then
                return string.format("%s（共 %d 个）", base_subtitle, total_count)
            end
            return string.format("%s（%d / %d）", table.concat(parts, " · "), matched_count, total_count)
        end

        local function applySourceFilter(query, group)
            if query ~= nil then
                active_query = util.trim(query)
                PlgState.last_source_filter_query = active_query
            end
            if group ~= false then
                active_group = group
            end
            local normalized_query = string.lower(active_query)
            local filtered_items = {}

            for _, item in ipairs(all_source_items) do
                local group_ok = (active_group == nil) or (item._group_set and item._group_set[active_group] == true)
                if group_ok then
                    local matches = normalized_query == ""
                        or string.find(string.lower(item.bookSourceName), normalized_query, 1, true)
                        or string.find(string.lower(item.bookSourceUrl), normalized_query, 1, true)
                        or (item.bookSourceGroup
                            and string.find(string.lower(item.bookSourceGroup), normalized_query, 1, true))
                    if matches then
                        table.insert(filtered_items, item)
                    end
                end
            end

            updateToolbar(true)
            local subtitle = buildSubtitle(#filtered_items)
            source_list_menu:switchItemTable(nil, withAllRow(filtered_items), nil, nil, subtitle)
            if #filtered_items == 0 then
                MessageBox:notice("没有匹配的书源")
            end
        end

        local function openSourceFilter()
            MessageBox:input("请输入书源名称、URL 或分组：", function(query)
                if query ~= nil then applySourceFilter(query, false) end
            end, {
                title = "筛选书源",
                input_hint = "名称、URL 或分组",
                input = active_query ~= "" and active_query or PlgState.last_source_filter_query,
            })
        end

        local function clearFilter()
            applySourceFilter("", nil)
        end

        local function openFilterPicker()
            local dialog
            local entries = {{ name = nil, label = string.format("全部分组 (%d)", total_count) }}
            for _, g in ipairs(group_list) do
                entries[#entries + 1] = {
                    name = g.name,
                    label = string.format("%s (%d)", g.name, g.count),
                }
            end
            local rows = {{{
                text = Icons.FA_SEARCH .. " 关键词筛选" .. (active_query ~= "" and ("：" .. active_query) or ""),
                callback = function()
                    UIManager:close(dialog)
                    openSourceFilter()
                end,
            }}}
            local row, columns
            for _, entry in ipairs(entries) do
                local selected = entry.name == active_group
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
                            applySourceFilter(nil, entry.name)
                        end
                    end,
                }
            end
            dialog = require("Legado/Helper/BottomSheetDialog"):new{
                title = "筛选书源",
                buttons = rows,
            }
            UIManager:show(dialog)
        end

        local function refreshSources()
            local started, err = Backend:BookSourcesAndRulesAsync(true)
            if started == true then
                MessageBox:notice("已加入书源刷新任务")
            elseif err then
                MessageBox:notice(tostring(err))
            end
        end

        updateToolbar = function(defer_update)
            if not source_list_menu then return end
            local actions = {{
                id = "filter",
                svg = "filter.svg",
                icon = "appbar.search",
                callback = openFilterPicker,
            }}
            local has_filter = active_query ~= "" or active_group ~= nil
            if has_filter then
                actions[#actions + 1] = {
                    id = "clear",
                    svg = "clear.svg",
                    text = "清除",
                    callback = clearFilter,
                }
            end
            if not Backend:_isLocal() and not has_filter then
                actions[#actions + 1] = {
                    id = "refresh",
                    icon = "cre.render.reload",
                    callback = refreshSources,
                }
            end
            if options.help_text then
                actions[#actions + 1] = {
                    id = "help",
                    icon = "info",
                    callback = function()
                        local text = "点漏斗可按分组和关键词筛选，点「清除」可查看全部书源。"
                        MessageBox:info(options.help_text .. "\n\n" .. text)
                    end,
                }
            end
            if multi_select then
                actions[#actions + 1] = {
                    id = "confirm",
                    text = selected_count > 0 and string.format("确定(%d)", selected_count) or "确定",
                    callback = function()
                        if H.is_func(selectCallback) then
                            selectCallback(selectedItems(), source_list_menu)
                        end
                    end,
                }
            end
            TitleBarActions.apply(source_list_menu, actions, defer_update)
        end

        source_list_menu = self:createMenu{
            title = options.title or "选择书源",
            subtitle = buildSubtitle(total_count),
            item_table = withAllRow(source_list_menu_table),
            items_per_page = 15,
            title_bar_left_icon = options.title_bar_left_icon,
            onLeftButtonTap = options.onLeftButtonTap,
            onMenuSelect = function(menu_self, item)
                if multi_select then
                    if item._is_all_sources then
                        if H.is_func(selectCallback) then
                            selectCallback({}, menu_self)
                        end
                        return
                    end
                    if selected_map[item.url] then
                        selected_map[item.url] = nil
                        selected_count = selected_count - 1
                    else
                        selected_map[item.url] = true
                        selected_count = selected_count + 1
                    end
                    item.text = (selected_map[item.url] and "☑ " or "☐ ") .. (item._raw_text or item.bookSourceName)
                    if menu_self.item_table[1] and menu_self.item_table[1]._is_all_sources then
                        menu_self.item_table[1].text = (selected_count == 0 and "✓ " or "") .. "全部书源（清空勾选）"
                    end
                    updateToolbar(true)
                    DPadFocus.updateKeepFocus(menu_self, item, true)
                    return
                end
                if H.is_func(selectCallback) then
                    selectCallback(item, menu_self)
                end
            end,
            close_callback = function()
                UIManager:close(source_list_container)
                source_list_container = nil
            end
        }
        source_list_menu.onLeftButtonHold = options.onLeftButtonHold
        if options.onMenuHold then
            source_list_menu.onMenuHold = options.onMenuHold
        end
        DPadFocus.bindKeyboard(source_list_menu, "OpenSourceFilter", {{ "/" }}, openFilterPicker)
        DPadFocus.bindMenuToggle(source_list_menu)
        DPadFocus.bindBackClearFilter(source_list_menu, function()
            return active_query ~= "" or active_group ~= nil
        end, clearFilter)
        updateToolbar()
        source_list_container = self:menuCenterShow(source_list_menu)

    end, function(err_msg)
        MessageBox:notice('列表请求失败:', tostring(err_msg))
    end)
end

function M:showSourceContextMenu(item)
    if not item then return end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local source_name = item.bookSourceName or item.name or "当前书源"
    local source_actions = {
        {
            text = "测试",
            callback = function()
                UIManager:close(dialog)
                LocalExtension.testSource(item)
            end,
        },
    }
    local has_login = item.hasLogin
    if has_login == nil and Backend.dbManager
            and type(Backend.dbManager.getBookSourceByUrl) == "function" then
        local source = Backend.dbManager:getBookSourceByUrl(Backend:getCurrentBookShelfId(), item.bookSourceUrl or item.url)
        has_login = require("Legado.Helper.BookSourceLogin").hasLogin(source)
    end
    if has_login == true then
        source_actions[#source_actions + 1] = {
            text = "登录",
            callback = function()
                UIManager:close(dialog)
                LocalExtension.showSourceLogin(item)
            end,
        }
    end
    local function clear_source(action, label)
        UIManager:close(dialog)
        Backend:closeDbManager()
        TaskProg.loading("正在" .. label, function()
            return Backend:loginBookSource({bookSourceUrl = item.bookSourceUrl or item.url, action = action})
        end, function(state, response)
            if state ~= true then return end
            Backend:HandleResponse(response, function(result)
                MessageBox:notice(result.message)
            end, function(err)
                MessageBox:error(label .. "失败", tostring(err))
            end)
        end, nil, true)
    end
    local buttons = {}
    for _, action in ipairs(source_actions) do buttons[#buttons + 1] = {action} end
    buttons[#buttons + 1] = {{text = "清除cache", callback = function() clear_source("clear_cache", "清除cache") end}}
    buttons[#buttons + 1] = {{text = "清除cookie", callback = function() clear_source("logout", "清除cookie") end}}
    buttons[#buttons + 1] = {{text = "取消", callback = function() UIManager:close(dialog) end}}
    dialog = ButtonDialog:new{
        title = "书源操作：" .. source_name,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:openLocalBookSourceSettings()
    self:selectBookSource(function(item)
        if item then
            self:showSourceContextMenu(item)
        end
    end, {
        title = "书源设置",
        help_text = "本设置仅用于本地解析，不影响服务端。\n\n如需登录，点选标有 [登录] 的书源，再选「登录」填写凭证。",
        loading_text = "获取书源列表 ",
        empty_text = "本地没有可用书源",
        sort_has_login = true,
    })
end

function M:changeBookSource(bookinfo)
    if not (self.bookinfo and bookinfo) then
        MessageBox:notice('参数错误')
        return
    end
    local new_bookinfo = {
        bookUrl = self.bookinfo.bookUrl,
        newUrl = bookinfo.bookUrl,
        bookSourceUrl = bookinfo.origin,
        name = self.bookinfo.name,
        author = self.bookinfo.author,
        originName = bookinfo.originName,
    }

    if not (H.is_str(self.bookinfo.bookUrl) and H.is_str(bookinfo.bookUrl) and H.is_str(bookinfo.origin)) then
        MessageBox:notice('参数错误')
        return
    end
    local target_source_name = bookinfo.originName or bookinfo.origin or "未知源"
    local t_change_start = Probe.start("Source", "执行换源", self.bookinfo.name, string.format("-> 新源: %s", target_source_name))
    self:withLoading("更换中 ", Backend.async:changeBookSource(new_bookinfo), function()
        Probe.done("Source", "执行换源", self.bookinfo.name, t_change_start, "200 OK", nil, string.format("新源: %s", target_source_name))
        MessageBox:notice('换源成功')
        self:modifySuccessCallback(true)
    end, function(err_msg)
        Probe.fail("Source", "执行换源", self.bookinfo.name, t_change_start, tostring(err_msg))
        MessageBox:error(err_msg or '操作失败')
    end)
end

return M
