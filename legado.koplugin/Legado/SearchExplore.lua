local Icons = require("Legado.res.icons")
local Backend = require("Legado/Backend")
local logger = require("logger")
local utf8c = require("Legado.Helper.utf8proc")
local Error = require("Legado.Helper.Error")
local H = require("Legado/Helper")
local MessageBox = require("Legado/MessageBox")
local Probe = require("Legado.Helper.Probe")
local TaskProg = require("Legado.task.Progress")
local Menu = require("Legado.book_list.Search")
local Font = require("ui/font")
local TextWidget = require("ui/widget/textwidget")
local Size = require("ui/size")
local ButtonTable = require("ui/widget/buttontable")
local DPadFocus = require("Legado.Helper.DPadFocus")
local UIManager = require("ui/uimanager")
local Device = require("device")
local util = require("util")
local Queue = require("Legado.task.v2")
local Store = {}
local expired_purged = false

local function trimCategoryField(text)
    local first, last = 1, #text
    while first <= last do
        if text:sub(first, first + 2) == "　" then first = first + 3
        elseif text:sub(first, first):match("%s") then first = first + 1
        else break end
    end
    while last >= first do
        if last >= 3 and text:sub(last - 2, last) == "　" then last = last - 3
        elseif text:sub(last, last):match("%s") then last = last - 1
        else break end
    end
    return text:sub(first, last)
end

local function truncateUtf8(s, n)
    if type(s) ~= "string" or utf8c.len(s) <= n then return s end
    return utf8c.sub(s, 1, n) .. "…"
end

local function isCancelMessage(msg)
    return msg == "已取消" or msg == "user_cancelled" or msg == "cancelled"
        or (type(msg) == "string" and msg:lower():find("cancel", 1, true) ~= nil)
end

local function validateInput(text)
    return type(text) == "string" and text:gsub("%s+", "") ~= ""
end

local Page = Menu:extend{}
function Page:init()
    Menu.init(self)
    DPadFocus.bindMenuToggle(self, {
        get_top_range = function(p) return p:getToolbarLayoutRange() end,
        get_top_x = function(p) return p.toolbar_default_x or 1 end,
    })
    DPadFocus.bindKeyboard(self, "OpenSearch", { { "/" } }, function(p)
        if p.on_search_shortcut then p.on_search_shortcut() end
    end)
end
function Page:getToolbarLayoutRange()
    if not (self.toolbar and self.toolbar.buttons_layout and #self.toolbar.buttons_layout > 0 and self.layout) then
        return nil, 0
    end
    local first_row = self.toolbar.buttons_layout[1]
    for y, row in ipairs(self.layout) do
        if row == first_row then
            return y, #self.toolbar.buttons_layout
        end
    end
    return nil, 0
end
function Page:onFocusMove(args)
    if Device:hasDPad() and args and args[2] == 0 and (args[1] == -1 or args[1] == 1) then
        local tb_y, tb_rows = self:getToolbarLayoutRange()
        if tb_y and tb_rows >= 2 and self.selected and self.selected.y >= tb_y + tb_rows then
            local rank_y = tb_y + 1
            local rank_row = self.layout[rank_y]
            if rank_row and #rank_row > 0 then
                local target_x = (args[1] == -1) and #rank_row or 1
                self:moveFocusTo(target_x, rank_y)
                return true
            end
        end
    end
    return Menu.onFocusMove(self, args)
end
function Page:_recalculateDimen(skip)
    local h = self.inner_dimen.h
    if self.toolbar then self.inner_dimen.h = h - self.toolbar:getSize().h end
    Menu._recalculateDimen(self, skip)
    self.inner_dimen.h = h
end
function Page:mergeTitleBarIntoLayout()
    if self.toolbar and Device:hasDPad() then
        for i, row in ipairs(self.toolbar.buttons_layout) do table.insert(self.layout, i, row) end
        self.selected.y = self.selected.y + #self.toolbar.buttons_layout
    end
    Menu.mergeTitleBarIntoLayout(self)
end
function Page:setControls(rows)
    if self.toolbar then table.remove(self.content_group, 2):free() end
    self.toolbar = ButtonTable:new{ width = self.inner_dimen.w, buttons = rows, show_parent = self }
    if Device:hasDPad() then self.toolbar:disableFocusManagement(self) end
    table.insert(self.content_group, 2, self.toolbar)
    self.content_group:resetLayout()
end
function Page:onGotoPage(new_page)
    Menu.onGotoPage(self, new_page)
    if self.on_page_changed then self.on_page_changed(self, new_page) end
    return true
end
function Page:onClose()
    if self.on_back_request and self.on_back_request() then return true end
    return Menu.onClose(self)
end

function Store.categoryDialog(title, entries, current, close_on_select)
    local dialog, rows, row, columns = nil, {}, nil, nil
    for _, entry in ipairs(entries) do
        local action = entry.kind == "action"
        local select = entry.kind == "select"
        local toggle = entry.kind == "toggle"
        local input = entry.kind == "text"
        local prefix = toggle and (entry.value .. " ")
            or select and (entry.title:match("^选择") and "" or "选择 · ")
            or input and "输入 · " or action and "操作 · " or ""
        local text = prefix .. entry.title
        if (action or select or toggle or input) and not entry.callback then text = text .. "（不可用）" end
        if entry == current then text = "✓ " .. text end
        local length = utf8c.len(text)
        local count = (entry.kind ~= "rank" or length > 14) and 1 or (length > 7 and 2 or 4)
        if not row or columns ~= count or #row == count then
            row, columns = {}, count
            rows[#rows + 1] = row
        end
        row[#row + 1] = { text = text, enabled = entry.callback ~= nil,
            align = not entry.callback and "left" or nil, font_bold = (not entry.callback or entry == current) or nil,
            avoid_text_truncation = true, callback = function()
                if not entry.callback then return end
                if close_on_select then UIManager:close(dialog) end
                if entry ~= current then entry.callback() end
            end }
    end
    dialog = require("Legado/Helper/BottomSheetDialog"):new{ title = title, buttons = rows }
    return dialog
end

function Store:withLoading(label, task_func, on_success, on_error, on_abort)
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
        async = not Backend:_isLocal() and not Backend:usesLocalExplore(),
    })
end

function Store:invalidateExploreCategories()
    self._explore_category_generation = (self._explore_category_generation or 0) + 1
end

function Store:selectExploreCategory(source, present, select_rank, on_search, opts)
    opts = opts or {}
    local bookSourceUrl = H.is_tbl(source) and (source.bookSourceUrl or source.url) or nil
    if not (H.is_str(bookSourceUrl) and bookSourceUrl ~= "") then
        if opts.silent_on_missing then return false end
        return MessageBox:error("书源参数缺失")
    end

    local bookSourceName = source.bookSourceName or source.name or bookSourceUrl
    self:invalidateExploreCategories()
    local generation = self._explore_category_generation
    local category_span = Probe.start("Source", "探索分类加载", bookSourceName)

    local decode_explore_url
    decode_explore_url = function(explore_url, operation, span)
        if not (H.is_str(explore_url) and explore_url ~= "") then
            Probe.done("Source", operation, bookSourceName, span, "EMPTY", "0 categories")
            return MessageBox:info("书源没有探索选项")
        end

        local json = require("json")
        local success, categories = pcall(json.decode, explore_url, json.decode.simple)
        if not (success and H.is_tbl(categories)) then
            categories = {}
            local normalized = explore_url
                :gsub("&&", "\n")
                :gsub("\r", "\n")
                :gsub("\n+", "\n")

            for line in normalized:gmatch("[^\n]+") do
                local title, url = line:match("^(.-)::(.*)$")
                local next_field = url and url:find("::", 1, true)
                if next_field then url = url:sub(1, next_field - 1) end
                table.insert(categories, { title = title or line, url = url })
            end
        end

        if not (H.is_tbl(categories) and #categories > 0) then
            Probe.fail("Source", operation, bookSourceName, span, "此源没有有效探索配置")
            return MessageBox:error("此源没有有效探索配置")
        end

        local busy = false
        local function current()
            return self._explore_category_generation == generation
        end
        local function run_action(action)
            if busy or not current() then return end
            busy = true
            local action_span = Probe.start("Source", "探索分类操作", bookSourceName)
            if not Backend:_isLocal() and Backend:usesLocalExplore() then Backend:closeDbManager() end
            self:withLoading("正在执行发现按钮...", Backend.async:getBookSourcesExploreUrl(bookSourceUrl, nil, { action = action }), function(data)
                busy = false
                if not current() then
                    Probe.retry("Source", "探索分类操作", bookSourceName, action_span, "丢弃过期响应")
                    return
                end
                if H.is_tbl(data) and data.refreshExplore == true then
                    if not H.is_str(data.exploreUrl) then
                        Probe.fail("Source", "探索分类操作", bookSourceName, action_span, "服务器返回数据异常")
                        return MessageBox:notice("服务器返回数据异常")
                    end
                    if H.is_func(opts.on_explore_url) then opts.on_explore_url(data.exploreUrl, true) end
                    decode_explore_url(data.exploreUrl, "探索分类操作", action_span)
                else
                    Probe.done("Source", "探索分类操作", bookSourceName, action_span, "OK")
                    if H.is_tbl(data) and H.is_str(data.message) and data.message ~= "" then
                        MessageBox:notice(data.message)
                    end
                end
                if H.is_tbl(data) and H.is_tbl(data.openUrls) and H.is_tbl(data.openUrls[1]) then
                    require("Legado.spore.local.book_source_login_dialog")
                        .confirmOpenUrl(source, data.openUrls[1])
                end
                if H.is_tbl(data) and H.is_str(data.searchBook) and H.is_func(on_search) then
                    on_search(data.searchBook)
                end
            end, function(err)
                busy = false
                Probe.fail("Source", "探索分类操作", bookSourceName, action_span, err)
                if current() then MessageBox:notice(err or "发现按钮执行失败") end
            end, function(reason)
                busy = false
                local finish = isCancelMessage(reason) and Probe.retry or Probe.fail
                finish("Source", "探索分类操作", bookSourceName, action_span, tostring(reason))
            end)
        end
        local entries = {}
        local supports_actions = Backend:canRunExploreAction()
        local has_valid_line = false
        for _, category in ipairs(categories) do
            local title = H.is_tbl(category) and H.is_str(category.title) and trimCategoryField(category.title)
            if title and title ~= "" then
                local is_button = category.type == "button"
                local is_select = category.type == "select"
                local is_toggle = category.type == "toggle"
                local is_text = category.type == "text"
                local supported_button = is_button and supports_actions
                    and H.is_str(category.action) and category.action ~= ""
                local choices = {}
                if (is_select or is_toggle) and H.is_tbl(category.chars) then
                    for _, choice in ipairs(category.chars) do
                        if H.is_str(choice) and choice ~= "" then
                            choices[#choices + 1] = choice
                        end
                    end
                end
                local supported_select = is_select and supports_actions and #choices > 0
                local supported_toggle = is_toggle and supports_actions and #choices == 2
                local supported_text = is_text and supports_actions
                local toggle_value = (category.default == choices[2] and choices[2] or choices[1]) or ""
                local url = (category.type == nil or category.type == "url")
                    and H.is_str(category.url) and trimCategoryField(category.url)
                local is_url = url and url ~= ""
                local label = title
                if (is_select or is_text or is_button) and H.is_str(category.viewName) then
                    local literal = category.viewName:match("^'([^']+)'$")
                        or category.viewName:match('^"([^"]+)"$')
                    if literal and not literal:find("\\", 1, true) then label = literal end
                end
                local entry = { title = label, value = is_toggle and toggle_value or nil,
                    kind = is_toggle and "toggle" or is_select and "select" or is_text and "text"
                        or is_button and "action" or is_url and "rank" or "heading",
                    category_url = is_url and url or nil }
                entries[#entries + 1] = entry
                if supported_button or supported_select or supported_toggle or supported_text or is_url then
                    local action = category.action
                    local function choose(value)
                        local script = "infoMap.put(" .. json.encode(title) .. "," .. json.encode(value)
                            .. ");infoMap.save();" .. (H.is_str(action) and action ~= "" and action or "java.refreshExplore()")
                        run_action(script)
                    end
                    entry.callback = function()
                        if busy or not current() then return end
                        Probe.event("Source", "探索分类选择", function()
                            return string.format("source=%s title=%s type=%s", tostring(bookSourceName), title,
                                supported_toggle and "toggle" or supported_select and "select" or
                                    supported_text and "text" or supported_button and "button" or "url")
                        end)
                        if supported_toggle then
                            choose(toggle_value == choices[1] and choices[2] or choices[1])
                        elseif supported_text then
                            local dialog
                            dialog = MessageBox:input(label, nil, {
                                title = label,
                                input = H.is_str(category.default) and category.default or "",
                                buttons = {{
                                    { text = "取消", callback = function() UIManager:close(dialog) end },
                                    { text = "确定", is_enter_default = true, callback = function()
                                        local value = dialog:getInputText()
                                        UIManager:close(dialog)
                                        if H.is_str(value) then choose(value) end
                                    end },
                                }},
                            })
                        elseif supported_select then
                            local options = {}
                            for _, choice in ipairs(choices) do
                                options[#options + 1] = { title = choice, kind = "rank", callback = function()
                                    choose(choice)
                                end }
                            end
                            UIManager:show(Store.categoryDialog(title, options, nil, true))
                        elseif supported_button then
                            run_action(action)
                        else
                            select_rank(entry)
                        end
                    end
                    has_valid_line = true
                end
            end
        end

        if not has_valid_line then
            Probe.fail("Source", operation, bookSourceName, span, "无有效探索分类")
            return MessageBox:error("无有效探索分类")
        end

        present(entries)
        Probe.done("Source", operation, bookSourceName, span, "OK", function()
            return string.format("%d categories", #categories)
        end)
    end

    if H.is_str(opts.cached_explore_url) and opts.cached_explore_url ~= "" then
        decode_explore_url(opts.cached_explore_url, "探索分类缓存命中", category_span)
        return
    end

    if not Backend:_isLocal() and Backend:usesLocalExplore() then Backend:closeDbManager() end
    self:withLoading("正在获取探索信息...", Backend.async:getBookSourcesExploreUrl(bookSourceUrl), function(data)
        if self._explore_category_generation ~= generation then
            Probe.retry("Source", "探索分类加载", bookSourceName, category_span, "丢弃过期响应")
            return
        end
        if not (H.is_tbl(data) and H.is_str(data.exploreUrl)) then
            Probe.fail("Source", "探索分类加载", bookSourceName, category_span, "服务器返回数据异常")
            return MessageBox:notice("服务器返回数据异常")
        end
        if H.is_func(opts.on_explore_url) then opts.on_explore_url(data.exploreUrl, false) end
        decode_explore_url(data.exploreUrl, "探索分类加载", category_span)
    end, function(err_msg)
        Probe.fail("Source", "探索分类加载", bookSourceName, category_span, err_msg)
        if self._explore_category_generation == generation then
            MessageBox:notice(err_msg or "加载失败")
        end
    end, function(reason)
        local finish = isCancelMessage(reason) and Probe.retry or Probe.fail
        finish("Source", "探索分类加载", bookSourceName, category_span, tostring(reason))
    end)
end

function Store:addBookToLibrary(bookinfo, on_success)
    local book_name = (H.is_tbl(bookinfo) and bookinfo.name) or "未知书籍"
    local source_name = (H.is_tbl(bookinfo) and (bookinfo.originName or bookinfo.origin)) or "-"
    local t_add_start = Probe.start("Source", "书籍入库", book_name,
        string.format("(source: %s, url: %s)", source_name, tostring(bookinfo.bookUrl or "-")))
    self:withLoading("添加中 ", Backend.async:addBookToLibrary(bookinfo), function()
        Probe.done("Source", "书籍入库", book_name, t_add_start, "200 OK", nil, string.format("源: %s", source_name))
        MessageBox:notice("添加成功")
        if H.is_func(on_success) then
            UIManager:nextTick(on_success)
        end
    end, function(err_msg)
        Probe.fail("Source", "书籍入库", book_name, t_add_start, tostring(err_msg))
        MessageBox:error(err_msg or "操作失败")
    end)
end

function Store:showBookInfo(bookinfo, on_added)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and bookinfo.name ~= "") then
        return MessageBox:error("书籍信息错误")
    end
    local in_shelf = Backend:isBookInShelf(bookinfo.bookUrl)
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
                        local preview_opts = {}
                        if not in_shelf then
                            preview_opts.on_add_to_shelf = function(close_preview)
                                self:addBookToLibrary(bookinfo, function(...)
                                    if close_preview then close_preview() end
                                    if dialog then UIManager:close(dialog) end
                                    if on_added then on_added(...) end
                                end)
                            end
                        end
                        require("Legado/BookPreview").open(bookinfo, preview_opts)
                    end)
                end,
            },
            in_shelf and {
                text = "已在书架",
                enabled = false,
            } or {
                text = "添加",
                callback = function()
                    self:addBookToLibrary(bookinfo, on_added)
                end,
            },
        },
    }
    UIManager:show(dialog)
end

function Store.open(refresh, opts)
    if not Backend:canUseBookDiscovery() then return MessageBox:notice("当前模式不支持") end
    opts = opts or {}
    local conf = Backend:getSettings()
    local shelf_id = Backend:getCurrentBookShelfId()
    local scope = shelf_id and (shelf_id .. "\n" .. (conf.server_address or ""))
    local function storage(method, ...)
        local db = Backend.dbManager
        if not scope or not db then return end
        local ok, value = pcall(db[method], db, ...)
        if ok then return value end
        logger.warn("[Legado] 探索存储不可用", method, value)
    end
    if not expired_purged then expired_purged = storage("purgeExpiredExploreCache") ~= nil end
    local last = storage("getAppState", "explore", scope, "location") or {}
    last.search_input = storage("getAppState", "search", scope, "input")
    last.search_sources = storage("getAppState", "search", scope, "sources")
    local function remember(source_url, rank_url)
        if last.source_url == source_url and last.rank_url == rank_url then return end
        last.source_url = source_url
        last.rank_url = rank_url
        storage("setAppState", "explore", scope, "location", source_url and {source_url=source_url, rank_url=rank_url})
    end
    local function rememberSearchInput(text)
        if type(text) ~= "string" or text == "" then return end
        if last.search_input == text then return end
        last.search_input = text
        storage("setAppState", "search", scope, "input", text)
    end
    local function rememberSearchSources(list)
        if list == nil then
            last.search_sources = nil
        else
            local compact = {}
            for _, s in ipairs(list) do
                local u = s.url or s.bookSourceUrl
                if type(u) == "string" and u ~= "" then
                    compact[#compact + 1] = { url = u, name = s.name or s.bookSourceName or u }
                end
            end
            last.search_sources = compact
        end
        storage("setAppState", "search", scope, "sources", last.search_sources)
    end

    local Results = require("Legado/BookSourceResults")

    local menu, task, cancel_active
    local mode, generation, closed = "explore", 0, false
    local source, category, categories
    local explore_items, explore_footer, explore_page, explore_loaded = {}, nil, 1, false
    local search_kind, search_text
    local search_sources, search_scope_custom = {}, false
    if type(last.search_sources) == "table" then
        if #last.search_sources == 0 then
            search_scope_custom = true
        else
            local db = Backend.dbManager
            local valid, pruned = {}, false
            for _, s in ipairs(last.search_sources) do
                if type(s) == "table" and type(s.url) == "string" and s.url ~= "" then
                    local keep, name = true, s.name or s.url
                    if db and type(db.getBookSourceByUrl) == "function" then
                        local ok, row = pcall(db.getBookSourceByUrl, db, shelf_id, s.url, false)
                        if ok and (not row or row.enabled == false) then
                            keep = false
                        elseif ok and row and row.bookSourceName then
                            name = row.bookSourceName
                        end
                    end
                    if keep then
                        valid[#valid + 1] = { url = s.url, name = name, bookSourceUrl = s.url, bookSourceName = name }
                    else
                        pruned = true
                    end
                end
            end
            if #valid > 0 then
                search_scope_custom = true
                search_sources = valid
                if pruned then rememberSearchSources(valid) end
            else
                rememberSearchSources(nil)
            end
        end
    end
    local search_items, search_loading, search_last_index, search_has_more = {}, false, -1, nil

    local controls, selectSource, loadSource, loadBooks, loadSavedExplore
    local openSearchDialog, selectSearchSource, startSearch, startSingleSearch, startMultiSearch, returnToExplore

    local function effectiveSearchSources()
        if search_scope_custom then return search_sources end
        if source then return { source } end
        return {}
    end

    local function searchScopeLabel()
        local active = effectiveSearchSources()
        if #active == 0 then return "全部书源" end
        if #active == 1 then
            local s = active[1]
            return s.name or s.bookSourceName or "单源"
        end
        return string.format("已选 %d 源", #active)
    end

    local function selectedSourceUrls()
        local urls = {}
        for _, s in ipairs(effectiveSearchSources()) do
            if s.url then urls[#urls + 1] = s.url end
        end
        return urls
    end

    local stopSearch
    local function invalidate()
        stopSearch = nil
        generation = generation + 1
        if task then task:cancel(); task = nil end
        if cancel_active then
            local cancel = cancel_active
            cancel_active = nil
            pcall(cancel)
        end
        search_loading = false
    end

    local function resetCovers()
        if menu and menu.resetCoverCheck then menu:resetCoverCheck() end
    end

    local function setTitle(text)
        if not menu then return end
        menu.title = text
        if menu.title_bar and menu.title_bar.setTitle then
            menu.title_bar:setTitle(text)
        end
    end

    local function isCoverMode()
        local settings = Backend:getSettings()
        if mode == "search" then return settings.search_show_cover == true end
        return settings.shelf_layout ~= "list"
    end

    local function display(rows, keep)
        menu.display_mode = isCoverMode() and "cover" or "list"
        menu:switchItemTable(nil, rows, keep and -1 or nil)
    end

    local function status(text, callback)
        display({ { text = text, callback = callback, select_enabled = callback ~= nil } })
    end

    local function makeBookItem(book, show_origin)
        local item = Menu.bookItem(book)
        if show_origin and type(book.originName) == "string" and book.originName ~= "" then
            item.text = item.text .. "[" .. book.originName .. "]"
            item._list_text = item.text
        end
        local latest = book.latestChapterTitle
        if not isCoverMode() and type(latest) == "string" and latest ~= "" then
            item.mandatory = "最新：" .. latest
        end
        item.callback = function() Store:showBookInfo(book, refresh) end
        return item
    end

    local function allCategories()
        UIManager:show(Store.categoryDialog("全部榜单 · " .. source.name, categories, category, true))
    end

    controls = function()
        local width, sep = menu.inner_dimen.w, Size.line.medium
        local font_size = menu.font_size or 20
        local face = Font:getFace("cfont", font_size)
        local function buttonWidth(text, bold)
            local label = TextWidget:new{ text = text, face = face, bold = bold }
            local w = label:getWidth() + 2 * Size.padding.button
            label:free()
            return math.max(Device.screen:scaleBySize(52), w)
        end

        if mode == "search" then
            local back_label = "← 发现"
            local back_width = math.min(buttonWidth(back_label, true) + Size.padding.large, math.floor(width / 4))
            local search_btn_label = Icons.FA_SEARCH .. " 搜索"
            local search_btn_width = math.min(buttonWidth(search_btn_label, true) + 2 * Size.padding.large, math.floor(width / 3))
            local src_label = searchScopeLabel() .. " ▾"
            local row = {
                { text = back_label, font_size = font_size, width = back_width, callback = returnToExplore },
                { text = src_label, font_size = font_size, align = "left", callback = function()
                    selectSearchSource(search_text)
                end },
                { text = search_btn_label, font_size = font_size, width = search_btn_width, callback = function()
                    openSearchDialog(search_text)
                end },
            }
            if search_loading and stopSearch then
                row[#row + 1] = { text = "停止", width = math.min(buttonWidth("停止"), math.floor(width / 5)),
                    font_size = font_size, callback = stopSearch }
            end
            menu.toolbar_default_x = 2
            menu:setControls({ row })
            return
        end

        menu.toolbar_default_x = 1
        local search_label = Icons.FA_SEARCH .. " 搜书"
        local search_width = math.min(buttonWidth(search_label, true) + 2 * Size.padding.large, math.floor(width / 3))
        local rows = {{
            {
                text = source and (source.name .. " ▾") or "选择书源 ▾",
                align = "left",
                callback = selectSource,
                hold_callback = source and function()
                    Results:showSourceContextMenu({
                        bookSourceName = source.name,
                        bookSourceUrl = source.url,
                    })
                end or nil,
            },
            { text = search_label, font_size = font_size, width = search_width, callback = function()
                openSearchDialog()
            end },
        }}
        local ranks, has_actions = {}, false
        for _, entry in ipairs(categories or {}) do
            if entry.category_url then ranks[#ranks+1] = entry
            elseif entry.callback then has_actions = true end
        end
        local more_width = math.min(buttonWidth("\u{25BC} 全部", true), math.floor(width / 3))
        local function packRankRow(start_idx, allow_more, ensure_current, current_shown)
            local avail = #ranks - start_idx + 1
            for count = math.min(6, avail), 0, -1 do
                local more = allow_more and (has_actions or (start_idx + count - 1) < #ranks)
                local slot = (width - (more and more_width + sep or 0) - (count - 1) * sep) / math.max(1, count)
                local buttons, includes_current, fits = {}, current_shown, true
                for i = 1, count do
                    local rank = ranks[start_idx + i - 1]
                    if ensure_current and i == count and category and not includes_current then
                        rank = category
                    end
                    local selected = rank == category
                    includes_current = includes_current or selected
                    local text = (selected and "✓ " or "") .. rank.title
                    if count > 1 and buttonWidth(text, selected) > slot then fits = false; break end
                    buttons[i] = { text = text, font_size = font_size, font_bold = selected,
                        callback = function()
                            if selected then loadBooks(rank, 1, true) else rank.callback() end
                        end }
                end
                if fits then
                    if more then
                        buttons[#buttons + 1] = { text = "\u{25BC} 全部", font_size = font_size,
                            width = count > 0 and more_width or nil, callback = allCategories }
                    end
                    return buttons, count, includes_current
                end
            end
            return {}, 0, current_shown
        end

        if #ranks > 0 or has_actions then
            local row1, count1, shown1 = packRankRow(1, false, false, false)
            if count1 == #ranks and not has_actions then
                if #row1 > 0 then rows[#rows + 1] = row1 end
            elseif count1 == #ranks and has_actions then
                local single = packRankRow(1, true, true, false)
                if #single > 0 then rows[#rows + 1] = single end
            else
                if #row1 > 0 then rows[#rows + 1] = row1 end
                local row2 = packRankRow(count1 + 1, true, true, shown1)
                if #row2 > 0 then rows[#rows + 1] = row2 end
            end
        end
        menu:setControls(rows)
    end

    loadBooks = function(rank, page, force_refresh)
        invalidate()
        local token = generation
        mode = "explore"
        category = rank
        remember(source.url, rank.category_url)
        if page == 1 then
            resetCovers()
            explore_items = {}
            explore_footer = nil
            controls()
        end
        local function footer(text, callback)
            explore_footer = text and { text = text, callback = callback, select_enabled = callback ~= nil } or nil
            local rows = { unpack(explore_items) }
            if explore_footer then rows[#rows+1] = explore_footer end
            display(rows, page > 1)
        end
        if page == 1 and not force_refresh then
            local books = storage("getExploreCache", scope, source.url, "rank", rank.category_url, page)
            if type(books) == "table" then
                for _, book in ipairs(books) do
                    if type(book) == "table" and type(book.name) == "string" then
                        explore_items[#explore_items + 1] = makeBookItem(book, false)
                    end
                end
                if #explore_items > 0 then
                    footer(Icons.FA_ARROW_DOWN .. " 加载更多", function() loadBooks(rank, 2) end)
                    return
                end
            end
        end
        if page == 1 then status("正在加载：" .. rank.title) else footer("正在加载…") end
        local opts_req = { bookSourceUrl = source.url, ruleFindUrl = rank.category_url, page = page }
        task = Backend.async:exploreBook(opts_req):run(function(ok, response)
            if closed or token ~= generation then return end
            task = nil
            local function failed(err, stage)
                if err == "没有更多了" then return footer(#explore_items == 0 and "此榜单暂无书籍" or nil) end
                local reason = Error.extract_message(err or "未返回错误信息")
                footer((stage or "书源解析") .. "失败 · 点击重试\n" .. reason, function() loadBooks(rank, page, true) end)
            end
            if not ok then return failed(response, "后台任务") end
            Backend:HandleResponse(response, function(data)
                if type(data) ~= "table" then return failed("书单不是列表", "响应格式") end
                for _, book in ipairs(data) do
                    if type(book) == "table" and type(book.name) == "string" then
                        explore_items[#explore_items+1] = makeBookItem(book, false)
                    end
                end
                if #data == 0 then return footer(#explore_items == 0 and "此榜单暂无书籍" or nil) end
                if page == 1 and #explore_items > 0 then
                    storage("setExploreCache", scope, source.url, "rank", rank.category_url, page, data)
                end
                footer(Icons.FA_ARROW_DOWN .. " 加载更多", function() loadBooks(rank, page + 1) end)
            end, failed)
        end)
    end

    loadSource = function(item, force_refresh)
        local src_url = H.is_tbl(item) and (item.url or item.bookSourceUrl) or nil
        if not (H.is_str(src_url) and src_url ~= "") then return end
        local src_name = item.name or item.bookSourceName or src_url
        item = { url = src_url, name = src_name, bookSourceUrl = src_url, bookSourceName = src_name }
        invalidate()
        mode = "explore"
        explore_loaded = true
        if item.url ~= last.source_url then remember(item.url, nil) end
        source, categories, category = item, nil, nil
        explore_items, explore_footer = {}, nil
        setTitle("发现")
        controls(); status("暂无榜单 · 点击重新获取", function() loadSource(item, true) end)
        local cached_explore_url = not force_refresh and storage("getExploreCache", scope, item.url, "categories", "", 0)
        Store:selectExploreCategory(item, function(entries)
            categories = entries
            local chosen
            for _, rank in ipairs(entries) do
                if rank.category_url and (not chosen or rank.category_url == last.rank_url) then chosen = rank end
            end
            if chosen then return loadBooks(chosen, 1, force_refresh) end
            remember(item.url, nil)
            controls(); status("此书源没有可浏览的榜单，可查看全部或切换书源")
        end, function(rank) loadBooks(rank, 1) end, function(keyword)
            openSearchDialog(keyword)
        end, {
            silent_on_missing = true,
            cached_explore_url = cached_explore_url,
            on_explore_url = function(explore_url, reset_books)
                if reset_books then storage("clearExploreSource", scope, item.url) end
                storage("setExploreCache", scope, item.url, "categories", "", 0, explore_url)
            end,
        })
    end

    selectSource = function()
        if Backend:usesLocalExplore() and not require("Legado.LocalExtension").available() then return MessageBox:notice("扩展不可用") end
        Results:selectBookSource(function(item, picker)
            picker:onClose(); loadSource(item)
        end, { explore_only = true, title = "切换书源", subtitle = "选择支持发现的书源" })
    end

    loadSavedExplore = function()
        explore_loaded = true
        if not (H.is_str(last.source_url) and last.source_url ~= "" and Backend.dbManager) then
            if last.source_url == "" then remember(nil, nil) end
            return
        end
        local db = Backend.dbManager
        local ok, saved, synced = pcall(function()
            local row = db:getBookSourceByUrl(shelf_id, last.source_url, false)
            return row, not row and db:getBookSourcesSyncTime(shelf_id) > 0
        end)
        if ok and saved and saved.enabled ~= false and saved.enabledExplore ~= false then
            if not Backend:usesLocalExplore() or require("Legado.LocalExtension").available() then
                loadSource({ url = last.source_url, name = saved.bookSourceName, bookSourceUrl = last.source_url,
                    bookSourceName = saved.bookSourceName })
            end
        elseif ok and (saved or synced) then
            remember(nil, nil)
            status("上次书源已不可用，点击重新选择", selectSource)
        end
    end

    local function renderSearchRows(footer_text, footer_cb, keep_page)
        local rows = { unpack(search_items) }
        if footer_text then
            rows[#rows + 1] = { text = footer_text, callback = footer_cb, select_enabled = footer_cb ~= nil }
        end
        display(rows, keep_page)
    end

    startSingleSearch = function(keyword, target_source)
        if not (validateInput(keyword) and type(target_source) == "table" and target_source.url) then return end
        if mode == "explore" then explore_page = menu.page or 1 end
        invalidate()
        local token = generation
        mode = "search"
        search_kind = "single"
        search_text = keyword
        search_items = {}
        search_last_index = -1
        search_has_more = nil
        search_loading = true
        rememberSearchInput(keyword)

        local key_title = truncateUtf8(keyword, 12)
        resetCovers()
        setTitle(key_title .. " · 搜索中…")
        stopSearch = function()
            if not search_loading then return end
            invalidate()
            controls()
            setTitle(key_title .. " · 已停止")
            status("已停止搜索 · 点击重试", function() startSingleSearch(keyword, target_source) end)
        end
        controls()
        status("正在搜索「" .. keyword .. "」…")

        local search_opts = {
            search_text = keyword,
            book_source_url = target_source.url,
        }
        task = Backend.async:searchBookSingle(search_opts):run(function(ok, response)
            if closed or token ~= generation then return end
            task = nil
            search_loading = false
            stopSearch = nil
            controls()
            local function failed(err, stage)
                local reason = Error.extract_message(err or "搜索请求失败")
                setTitle(key_title .. " · 失败")
                status((stage or "搜索") .. "失败 · 点击重试\n" .. reason, function()
                    startSingleSearch(keyword, target_source)
                end)
            end
            if not ok then return failed(response, "后台任务") end
            Backend:HandleResponse(response, function(data)
                if type(data) ~= "table" then return failed("服务器返回数据错误", "响应格式") end
                for _, book in ipairs(data) do
                    if type(book) == "table" and type(book.name) == "string" then
                        search_items[#search_items + 1] = makeBookItem(book, false)
                    end
                end
                setTitle(string.format("%s · %d 本", key_title, #search_items))
                if #search_items == 0 then
                    return status("未找到相关书籍 · 点击切换书源或重搜", function() openSearchDialog(keyword) end)
                end
                display(search_items, false)
            end, failed)
        end)
    end

    startMultiSearch = function(keyword, is_more_call)
        if is_more_call and search_loading then return end
        if not validateInput(keyword) then return MessageBox:notice("参数错误") end

        local key_title = truncateUtf8(keyword, 12)
        if not is_more_call then
            if mode == "explore" then explore_page = menu.page or 1 end
            invalidate()
            mode = "search"
            search_kind = "multi"
            search_text = keyword
            search_items = {}
            search_last_index = -1
            search_has_more = nil
            rememberSearchInput(keyword)
            resetCovers()
        else
            search_last_index = (search_last_index ~= nil and search_last_index >= 0) and search_last_index or -1
        end

        local token = generation
        search_loading = true

        stopSearch = function()
            if not search_loading then return end
            invalidate()
            controls()
            setTitle(string.format("%s · %d 本（已停止）", key_title, #search_items))
            if #search_items == 0 then
                status("已停止搜索 · 点击重试", function() startMultiSearch(keyword, false) end)
            else
                renderSearchRows(nil, nil, true)
            end
        end

        controls()
        setTitle(#search_items > 0
            and string.format("%s · %d 本（搜索中…）", key_title, #search_items)
            or (key_title .. " · 搜索中…"))
        renderSearchRows("正在搜索更多书源…", nil, is_more_call)
        UIManager:forceRePaint()

        local t_search_start = Probe.start("Source", "多源搜索", keyword,
            string.format("(last_index: %s, is_more: %s)", tostring(search_last_index), tostring(is_more_call or false)))
        local cancel_func
        local finished = false

        local active = effectiveSearchSources()
        local multi_urls = #active > 0 and selectedSourceUrls() or nil
        cancel_func = Backend:searchBookMulti({
            search_text = keyword,
            last_index = search_last_index,
            book_source_urls = multi_urls,
        }, function(chunk)
            if closed or token ~= generation then return end
            if type(chunk) == "table" then
                for _, book in ipairs(chunk) do
                    if type(book) == "table" and type(book.name) == "string" then
                        search_items[#search_items + 1] = makeBookItem(book, true)
                    end
                end
            end
            Probe.event("Source", "搜索分片推流",
                string.format("chunk_size=%d total=%d last_index=%s", #(chunk or {}), #search_items, tostring(search_last_index or "-")))
            setTitle(string.format("%s · %d 本（搜索中…）", key_title, #search_items))
            renderSearchRows("正在搜索更多书源…", nil, true)
        end, function(success, msg, last_index)
            if closed or token ~= generation then return end
            finished = true
            search_loading = false
            stopSearch = nil
            controls()
            if cancel_active == cancel_func then cancel_active = nil end
            cancel_func = nil

            local clean_msg = (msg ~= nil and msg ~= "") and Error.extract_message(msg) or nil
            local is_normal_end = clean_msg == "没有更多了"
            local has_more = nil
            if success and not is_normal_end and type(last_index) == "number"
                    and last_index >= 0 and search_last_index ~= last_index then
                search_last_index = last_index
                has_more = true
            end
            search_has_more = has_more

            local is_cancel = isCancelMessage(clean_msg)
            if success then
                Probe.done("Source", "多源搜索", keyword, t_search_start, "200 OK",
                    string.format("%d items", #search_items), string.format("has_more=%s", tostring(has_more or false)))
            elseif is_cancel then
                Probe.retry("Source", "多源搜索取消", keyword, t_search_start, clean_msg or "cancelled")
            else
                Probe.fail("Source", "多源搜索", keyword, t_search_start, clean_msg or "搜索失败")
            end

            if has_more then
                setTitle(string.format("%s · %d 本（还有更多）", key_title, #search_items))
                renderSearchRows(Icons.FA_ARROW_DOWN .. " 加载更多", function() startMultiSearch(keyword, true) end, true)
            elseif success or is_normal_end then
                setTitle(string.format("%s · %d 本", key_title, #search_items))
                if #search_items == 0 then
                    status("未找到相关书籍 · 点击重新搜索", function() openSearchDialog(keyword) end)
                else
                    renderSearchRows(nil, nil, true)
                end
            elseif is_cancel then
                setTitle(string.format("%s · %d 本（已取消）", key_title, #search_items))
                if #search_items == 0 then
                    status("已取消搜索 · 点击重试", function() startMultiSearch(keyword, false) end)
                else
                    renderSearchRows(nil, nil, true)
                end
            else
                local reason = clean_msg or "搜索失败"
                setTitle(key_title .. " · 已中止（" .. truncateUtf8(reason, 12) .. "）")
                renderSearchRows("搜索中止 · 点击重试\n" .. reason, function()
                    startMultiSearch(keyword, #search_items > 0)
                end, true)
            end

            if success and clean_msg and not is_normal_end then
                MessageBox:notice(clean_msg)
            end
        end)
        if not finished then cancel_active = cancel_func end
    end

    startSearch = function(keyword)
        local active = effectiveSearchSources()
        if #active == 1 and not Backend:_isLegadoApp() then
            return startSingleSearch(keyword, active[1])
        end
        return startMultiSearch(keyword, false)
    end

    selectSearchSource = function(keyword, on_picked)
        Results:selectBookSource(function(selected, picker)
            picker:onClose()
            search_scope_custom = true
            search_sources = H.is_tbl(selected) and selected or {}
            rememberSearchSources(search_sources)
            if H.is_func(on_picked) then
                on_picked()
            elseif validateInput(keyword) then
                startSearch(keyword)
            end
        end, {
            multi_select = true,
            selected_urls = selectedSourceUrls(),
            title = "选择书源",
            subtitle = keyword and ("关键词：" .. keyword) or "单选或勾选多个书源",
        })
    end

    openSearchDialog = function(def_input)
        local dialog
        local default_val = def_input or last.search_input
        local hint = "请键入要搜索的书籍或作者名称：\n(多源搜索可使用 '=书名' 语法精确匹配)"
        dialog = MessageBox:input(hint, nil, {
            title = "搜书 · " .. searchScopeLabel(),
            input_hint = "如：剑来",
            input = default_val,
            buttons = {{
                { text = "选书源", callback = function()
                    local text = util.trim(dialog:getInputText() or "")
                    UIManager:close(dialog)
                    if text ~= "" then rememberSearchInput(text) end
                    selectSearchSource(text ~= "" and text or default_val, function()
                        if validateInput(text) then
                            startSearch(text)
                        else
                            openSearchDialog(default_val)
                        end
                    end)
                end },
                { text = "搜索", is_enter_default = true, callback = function()
                    local text = util.trim(dialog:getInputText() or "")
                    if not validateInput(text) then
                        return MessageBox:notice("请输入有效书籍或作者名称")
                    end
                    UIManager:close(dialog)
                    rememberSearchInput(text)
                    UIManager:nextTick(function() startSearch(text) end)
                end },
                { text = "取消", id = "close", callback = function()
                    UIManager:close(dialog)
                    if mode == "explore" and not explore_loaded then loadSavedExplore() end
                end },
            }},
        })
    end

    returnToExplore = function()
        if mode ~= "search" then return false end
        invalidate()
        mode = "explore"
        search_items = {}
        search_has_more = nil
        search_last_index = -1
        setTitle("发现")
        controls()
        if #explore_items > 0 or explore_footer then
            local rows = { unpack(explore_items) }
            if explore_footer then rows[#rows + 1] = explore_footer end
            menu.page = explore_page or 1
            display(rows, true)
        else
            status("选择书源开始浏览，或直接搜书", selectSource)
            if not explore_loaded then loadSavedExplore() end
        end
        return true
    end

    menu = Page:new{
        title = "发现",
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        is_enable_shortcut = false,
        items_mandatory_font_size = 14,
        multilines_forced = true,
        multilines_show_more_text = false,
        onMenuSelect = function(_, item) if item.callback then item.callback() end; return true end,
        onLeftButtonTap = function() selectSource() end,
        on_search_shortcut = function() openSearchDialog(mode == "search" and search_text or nil) end,
        on_back_request = returnToExplore,
        on_page_changed = function(menu_self, new_page)
            if mode == "search" and search_kind == "multi"
                    and new_page == menu_self.page_num
                    and search_has_more and not search_loading then
                UIManager:nextTick(function()
                    if not closed and mode == "search" and search_kind == "multi"
                            and search_has_more and not search_loading then
                        startMultiSearch(search_text, true)
                    end
                end)
            end
        end,
        close_callback = function()
            closed = true
            invalidate()
            Store:invalidateExploreCategories()
            search_items = {}
            explore_items = {}
            explore_footer = nil
            categories = nil
        end,
    }
    controls(); status("选择书源开始浏览，或直接搜书", selectSource)
    UIManager:show(menu)
    if opts.open_search then
        UIManager:nextTick(function()
            if not closed then openSearchDialog(opts.search_input) end
        end)
    else
        loadSavedExplore()
    end
    return menu
end
return Store
