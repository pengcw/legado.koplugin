local BD = require("ui/bidi")
local util = require("util")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local Device = require("device")
local time = require("ui/time")
local SpinWidget = require("ui/widget/spinwidget")
local ButtonDialog = require("ui/widget/buttondialog")
local Screen = Device.screen

local Backend = require("Legado/Backend")
local LocalExtension = require("Legado.LocalExtension")
local Icons = require("Legado.res.icons")
local MessageBox = require("Legado/MessageBox")
local TaskProg = require("Legado.task.Progress")
local H = require("Legado/Helper")
local PlgState = require("Legado/PlgState")
local logger = require("logger")
local Probe = require("Legado.Helper.Probe")
local TocMenu = require("Legado.Helper.TocMenu")
local DPadFocus = require("Legado.Helper.DPadFocus")

local ChapterListing = TocMenu:extend{
    name = "chapter_listing",
    title = "catalogue",
    title_bar_left_icon = "appbar.menu",
    title_bar_fm_style = nil,

    bookinfo = nil,
    all_chapters_count = nil,
    on_return_callback = nil,
    on_show_chapter_callback = nil,
    _ui_refresh_time = nil,
    refresh_menu_key = nil,

    _opening_chapter = nil,
    _force_refresh_after_clear = nil,
}

function ChapterListing.getDefaultWidthRatio()
    return Screen:getHeight() >= Screen:getWidth() * 1.6 and 0.8 or 0.6
end

function ChapterListing.getWidthRatio()
    local ratio = Backend:getSettings().toc_width_ratio
    if type(ratio) == "number" and ratio >= 0.4 and ratio <= 1 then
        return ratio
    end
    return ChapterListing.getDefaultWidthRatio()
end

function ChapterListing:init()
    self.sidebar_mode = self.sidebar_mode == true
    local width, height = Screen:getWidth(), Screen:getHeight()
    self.width = self.sidebar_mode and math.floor(width * ChapterListing.getWidthRatio()) or width
    self.height = height
    self.covers_fullscreen = not self.sidebar_mode
    self.title_bar_fm_style = not self.sidebar_mode or nil
    if self.sidebar_mode then
        self.subtitle = nil
    end
    self.onLeftButtonTap = function()
        self:openMenu()
    end

    Menu.init(self)
    if self.sidebar_mode then self[1].radius = 0 end
    self:setupTitleBarActions(
        function() self:toggleSortMode() end,
        function() self:onRefreshChapters() end
    )

    if Device:hasKeys() then
        self.refresh_menu_key = Device:hasKeyboard() and "F5" or "Home"
        self.key_events.RefreshChapters = {{ self.refresh_menu_key }}
    end
    DPadFocus.bindKeyboard(self, "ToggleSort", {{ "s" }}, function(c) c:toggleSortMode() end)
    DPadFocus.bindKeyboard(self, "GotoLastRead", {{ "g" }}, function(c) c:gotoLastReadChapter() end)
    DPadFocus.bindMenuToggle(self)

    self:initDPadKeys()
    self:initButtons()
    self:refreshItems(nil, true)
end

function ChapterListing:refreshItems(no_recalculate_dimen, go_last_read)
    local book_cache_id = self.bookinfo.cache_id
    local chapter_cache_data = Backend:getAllChaptersByUI(book_cache_id)
    self:renderChapters(chapter_cache_data, { no_recalculate_dimen = no_recalculate_dimen })
    if go_last_read then
        self:gotoLastReadChapter()
    end
end

function ChapterListing:generateEmptyViewItemTable()
    local hint = (self.refresh_menu_key and not Device:isTouchDevice())
    and string.format("press the %s button", self.refresh_menu_key)
     or "swiping down"
    return {{
        text = string.format("Chapter list is empty. Try %s to refresh.", hint),
        dim = true,
        select_enabled = false,
    }}
end

function ChapterListing:getActualLastReadChapter()
    if H.is_num(self._synced_chapter_index) then
        return self._synced_chapter_index
    end
    local book_cache_id = self.bookinfo and self.bookinfo.cache_id
    local current_reading = PlgState:readingChapter()
    if current_reading and current_reading.book_cache_id == book_cache_id and H.is_num(current_reading.chapters_index) then
        return current_reading.chapters_index
    end
    local dur_idx = self.bookinfo and tonumber(self.bookinfo.durChapterIndex)
    if book_cache_id then
        local db_last = Backend:getLastReadChapter(book_cache_id)
        if H.is_num(db_last) and db_last >= 0 then
            return db_last
        end
    end
    return dur_idx or 0
end

function ChapterListing:isDescSort()
    return Backend:chapterSortingMode(self.bookinfo.cache_id) == "DESC"
end

function ChapterListing:getHighlightedChapterIndex()
    return self:getActualLastReadChapter()
end

function ChapterListing:formatChapterMandatory(ch, is_volume, last_read_chapter)
    if is_volume then return "" end
    local mandatory = (ch.chapters_index == last_read_chapter and Icons.FA_THUMB_TACK or "") ..
                      (ch.isRead and Icons.FA_CHECK_CIRCLE or "") ..
                      (ch.isDownLoaded ~= true and Icons.FA_DOWNLOAD or "")
    return mandatory == "" and "  " or mandatory
end

function ChapterListing:onTapCloseAllMenus(arg, ges_ev)
    if self.sidebar_mode and ges_ev.pos:notIntersectWith(self.dimen) then
        self:onClose()
        return true
    end
    return Menu.onTapCloseAllMenus(self, arg, ges_ev)
end

function ChapterListing:onClose()
    self._opening_chapter = nil
    self._force_refresh_after_clear = nil
    Backend:closeDbManager()
    self:onReturn()
end

function ChapterListing:onReturn()
    Menu.onClose(self)
    if not self.sidebar_mode and H.is_func(self.on_return_callback) then
        UIManager:nextTick(function()
            self.on_return_callback()
        end)
    end
end

function ChapterListing:onCloseWidget()
    self._opening_chapter = nil
    self._force_refresh_after_clear = nil
    self.item_table_stack = {}
    Backend:closeDbManager()
    Menu.onCloseWidget(self)
end

function ChapterListing:updateReturnCallback(callback)
    if H.is_func(callback) then
        self.on_return_callback = callback
    end
end

function ChapterListing:fetchAndShow(bookinfo, onReturnCallBack, showChapterCallBack, accept_cached_results, visible, sidebar_mode)
    accept_cached_results = accept_cached_results or false

    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.cache_id)) then
        MessageBox:error('书籍信息出错')
        return
    end

    if not H.is_func(onReturnCallBack) then
        onReturnCallBack = function() end
    end

    local settings = Backend:getSettings()
    if not H.is_tbl(settings) then
        MessageBox:error('获取设置出错')
        return
    end

    local items_per_page, items_font_size, items_with_dots = TocMenu.getTocSettings(self.toc_items_per_page_default)

    local is_stream_image_mode = Backend:isBookTypeComic(bookinfo.cache_id) and Backend:bookStreamImageView(bookinfo.cache_id)

    local chapter_listing = ChapterListing:new{
        bookinfo = bookinfo,
        sidebar_mode = sidebar_mode == true,
        on_return_callback = onReturnCallBack,
        on_show_chapter_callback = showChapterCallBack,

        title = "目录",
        with_dots = items_with_dots,
        items_per_page = items_per_page,
        items_font_size = items_font_size,
        subtitle = not sidebar_mode and string.format("%s (%s)%s", bookinfo.name,
            (H.is_str(bookinfo.author) and bookinfo.author ~= "") and bookinfo.author or "未知作者",
            is_stream_image_mode and "[流式]" or "") or nil,
    }
    if visible == true then
        UIManager:show(chapter_listing)
    end
    return chapter_listing
end

function ChapterListing:gotoLastReadChapter()
    local last_read_chapter = self:getActualLastReadChapter()
    if H.is_num(last_read_chapter) and self.item_table then
        for v_idx, item in ipairs(self.item_table) do
            if item.chapters_index == last_read_chapter and not item.isVolume then
                self:switchItemTable(nil, self.item_table, v_idx)
                return
            end
        end
    end
end

function ChapterListing:onMenuChoice(item)
    if item.chapters_index == nil or item.isVolume then return true end
    if self._opening_chapter then return true end
    self._opening_chapter = true
    local book_cache_id = self.bookinfo.cache_id
    local chapters_index = item.chapters_index

    local chapter = Backend:getChapterInfoCache(book_cache_id, chapters_index)
    if self.onShowingReader then self:onShowingReader() end
    self:showReaderUI(chapter)
    return true
end

function ChapterListing:onMenuHold(item)
    if not item or item.isVolume then
        return true
    end

    local book_cache_id = self.bookinfo.cache_id
    local chapters_index = item.chapters_index
    if item.chapters_index == nil then
        self:onRefreshChapters()
        return true
    end
    local chapter = Backend:getChapterInfoCache(book_cache_id, chapters_index)
    local is_read = chapter.isRead
    local cacheFilePath = chapter.cacheFilePath
    local isDownLoaded = chapter.isDownLoaded
    local dialog
    local buttons = {{{
        text = table.concat({Icons.FA_CHECK_CIRCLE, (is_read and ' 取消' or ' 标记'), "已读"}),
        callback = function()
            UIManager:close(dialog)
            Backend:HandleResponse(Backend:MarkReadChapter({
                chapters_index = item.chapters_index,
                isRead = chapter.isRead,
                book_cache_id = chapter.book_cache_id
            }), function()
                self:refreshItems(true)

            end, function(err_msg)
                MessageBox:error('标记失败 ', err_msg)
            end)
        end
    }, {
        text = table.concat({Icons.FA_DOWNLOAD, (isDownLoaded and ' 刷新' or ' 下载'), '本章'}),
        callback = function()
            UIManager:close(dialog)
            Backend:HandleResponse(Backend:ChangeChapterCache({
                chapters_index = item.chapters_index,
                cacheFilePath = cacheFilePath,
                book_cache_id = chapter.book_cache_id,
                isDownLoaded = isDownLoaded,
                bookUrl = chapter.bookUrl,
                title = chapter.title,
                origin = chapter.origin,
                variable = chapter.variable,
                bookVariable = chapter.bookVariable,
                isVip = chapter.isVip,
                isPay = chapter.isPay,
                name = chapter.name,
            }), function()
                self:refreshItems(true)
                if isDownLoaded == true then
                    MessageBox:notice('删除成功')
                else
                    MessageBox:success('后台下载章节任务已添加，请稍后下拉刷新')
                end
            end, function(err_msg)
                MessageBox:error('失败:', err_msg)
            end)
        end
    }}, {{
        text = table.concat({Icons.CLOUD_OUTLINE, " 覆盖进度"}),
        callback = function()
            UIManager:close(dialog)
            self:syncProgressShow(chapter)
        end
    }, {
        text = table.concat({Icons.FA_BOOK, " 缓存后续"}),
        callback = function()
            UIManager:close(dialog)
            if not self.all_chapters_count then
                self.all_chapters_count = Backend:getChapterCount(book_cache_id)
            end
            local autoturn_spin = SpinWidget:new{
                value = 1,
                value_min = 1,
                value_max = tonumber(self.all_chapters_count),
                value_step = 1,
                value_hold_step = 5,
                ok_text = "缓存",
                title_text = "请选择需缓存的章数：",
                info_text = "(点击中间数字可直接输入)",
                extra_text = Icons.FA_DOWNLOAD .. " 缓存本章后全部",
                callback = function(autoturn_spin)
                    require("Legado/ExportDialog"):new({
                        bookinfo = self.bookinfo
                    }):cacheSelectedChapters(tonumber(chapters_index), autoturn_spin.value, function()
                        self:refreshItems(true)
                    end)
                end,
                extra_callback = function()
                    require("Legado/ExportDialog"):new({
                        bookinfo = self.bookinfo
                    }):cacheSelectedChapters(tonumber(chapters_index), nil, function()
                        self:refreshItems(true)
                    end)
                end
            }

            UIManager:show(autoturn_spin)
        end
    }}}
    if not Backend:canSyncProgress() then
        table.remove(buttons[2], 1)
    end
    if not isDownLoaded then
        local TaskQueue = require("Legado.task.v2")
        local paused_ch = TaskQueue.getChannel("PreloadBulk_" .. tostring(book_cache_id))
        local online = not (NetworkMgr and type(NetworkMgr.isConnected) == "function") or NetworkMgr:isConnected()
        local paused_count = 0
        if online and paused_ch and paused_ch.paused then
            local has_tasks, queued = paused_ch:hasTasks()
            if has_tasks then paused_count = queued or 0 end
        end
        local queue_row = { {
            text = table.concat({Icons.FA_DOWNLOAD, " 加入队列"}),
            callback = function()
                UIManager:close(dialog)
                local ok_q, res_q = Backend:preLoadingChapters({ chapter }, nil, nil, nil, { start_paused = true })
                if ok_q then
                    local added = H.is_tbl(res_q) and (res_q.added or 0) or 1
                    local is_paused = not H.is_tbl(res_q) or res_q.paused == true
                    if added == 0 then
                        MessageBox:notice("本章已在队列中")
                    else
                        MessageBox:notice(is_paused and "已加入队列（待启动）" or "已加入队列")
                    end
                else
                    MessageBox:error(tostring(res_q or "加入队列失败"))
                end
            end,
        } }
        if paused_count > 0 then
            queue_row[#queue_row + 1] = {
                text = string.format("启动队列（%d 章）", paused_count),
                callback = function()
                    UIManager:close(dialog)
                    paused_ch:resume()
                    MessageBox:notice(string.format("已启动队列（%d 章）", paused_count))
                end,
            }
        end
        buttons[#buttons + 1] = queue_row
    end

    local dialog_title = table.concat({"[", tostring(item.text), ']'})
    dialog = ButtonDialog:new{
        buttons = buttons,
        title = dialog_title,
        title_align = "center"
    }

    UIManager:show(dialog)
end

function ChapterListing:onSwipe(arg, ges_ev)
    local direction = BD.flipDirectionIfMirroredUILayout(ges_ev.direction)
    if direction == "south" then
        if NetworkMgr:isConnected() then
            UIManager:nextTick(function()
                self:onRefreshChapters()
            end)
        else
            NetworkMgr:runWhenConnected(function() self:onRefreshChapters() end)
        end
        return
    end
    Menu.onSwipe(self, arg, ges_ev)
end

function ChapterListing:onRefreshChapters()
        if not NetworkMgr:isConnected() then
            MessageBox:notice("操作失败, 请检查网络")
            return
        end
        if Backend:enforceRateLimit(self._ui_refresh_time, 2000) then
            MessageBox:notice("处理中")
            return
        end
        Backend.async:refreshChaptersCache({
            cache_id = self.bookinfo.cache_id,
            bookUrl = self.bookinfo.bookUrl,
            origin = self.bookinfo.origin,
            name = self.bookinfo.name,
            variable = self.bookinfo.variable,
            refresh = self._force_refresh_after_clear == true,
        }):loading("正在刷新章节数据 ", function(ok, result)
            if ok == true then
                Backend:HandleResponse(result, function()
                    self._force_refresh_after_clear = nil
                    MessageBox:notice('同步成功')
                    self.expanded_nodes = nil
                    self:refreshItems(nil, true)
                    self.all_chapters_count = nil
                    self._ui_refresh_time = time.now()
                end, function(err_msg)
                    pcall(function() Backend:onServiceError(err_msg) end)
                    MessageBox:notice(err_msg or '同步失败')
                    if err_msg ~= '处理中' then
                        MessageBox:notice("请检查并刷新书架")
                    end
                end)
            end
        end, { dismissable = true })
end

function ChapterListing:showReaderUI(chapter)
    self._synced_chapter_index = nil
    if H.is_func(self.on_show_chapter_callback) then
        self.on_show_chapter_callback(chapter)
    end
end

function ChapterListing:syncProgressShow(chapter)
    local is_upload = H.is_tbl(chapter)
    local has_provider = Backend:supportsProviderMethod(is_upload and "saveBookProgress" or "getBookshelf")
    local has_webdav = Backend:isWebDavSyncEnabled()
    if not has_provider and not has_webdav then
        MessageBox:notice(is_upload and "当前模式不支持上传" or "当前模式不支持拉取")
        return
    end

    local action = is_upload and "manual_upload" or "manual_pull"
    local target = (has_provider and has_webdav) and "provider+webdav"
        or (has_provider and "provider" or "webdav")
    local t_start = Probe.start("Progress", action, target)

    TaskProg.loading({
        text = "同步中 ",
        key = "sync_progress:" .. tostring(self.bookinfo and self.bookinfo.cache_id or ""),
        dismissable = true,
        async = not Backend:_isLocal() or has_webdav,
        runnable = function()
            if is_upload and H.is_num(chapter.chapters_index) then
                local last_err
                if has_provider then
                    local response = Backend:saveBookProgress(chapter)
                    if not (type(response) == 'table' and response.type == 'SUCCESS') then
                        last_err = (type(response) == 'table' and response.message) or "进度上传失败，请稍后重试"
                    end
                end
                if has_webdav then
                    local wd_res = require("Legado/WebDavProgress").uploadChapter(Backend, chapter, self.bookinfo)
                    if not (type(wd_res) == 'table' and wd_res.type == 'SUCCESS') then
                        last_err = (type(wd_res) == 'table' and wd_res.message) or "WebDAV 上传失败"
                    end
                end
                if last_err then
                    return { type = 'ERROR', message = last_err }
                end
                if has_provider then
                    return Backend:refreshLibraryCache()
                end
                Backend.dbManager:updateReadingProgress(
                    Backend:getCurrentBookShelfId(),
                    self.bookinfo and self.bookinfo.cache_id,
                    chapter.chapters_index,
                    chapter.name,
                    0
                )
                return { type = 'SUCCESS' }
            end
            if has_provider then
                local res = Backend:refreshLibraryCache()
                if has_webdav and type(res) == 'table' and res.type == 'SUCCESS' then
                    local wd = require("Legado/WebDavProgress").pullBook(Backend, self.bookinfo, { only_if_newer = true })
                    if type(wd) == 'table' and wd.type == 'ERROR' then
                        return wd
                    end
                end
                return res
            end
            return require("Legado/WebDavProgress").pullBook(Backend, self.bookinfo)
        end,
        callback = function(ok, result)
            if ok == true then
                if H.is_tbl(result) and result.type == "NOT_FOUND" then
                    Probe.done("Progress", action, target, t_start, 404, "NOT_FOUND")
                    MessageBox:notice(result.message or "远端暂无该书进度")
                    return
                end
                Backend:HandleResponse(result, function()
                    Probe.done("Progress", action, target, t_start, "OK")
                    local bookCacheId = self.bookinfo.cache_id
                    local bookinfo = Backend:getBookInfoCache(bookCacheId)
                    if H.is_tbl(bookinfo) and H.is_num(bookinfo.durChapterIndex) then
                        self.bookinfo = bookinfo
                        self._synced_chapter_index = bookinfo.durChapterIndex
                        Backend.dbManager:updateIsRead({
                            book_cache_id = bookCacheId,
                            chapters_index = bookinfo.durChapterIndex,
                        }, true, true)
                        if UIManager:isWidgetShown(self) then
                            self:refreshItems(true, true)
                        end
                        MessageBox:notice('同步完成')
                        self._ui_refresh_time = time.now()
                    end
                end, function(err_msg)
                    Probe.fail("Progress", action, target, t_start, tostring(err_msg))
                    logger.err("Legado progress sync failed:", action, target, tostring(err_msg))
                    MessageBox:error('同步失败：', tostring(err_msg))
                end)
            elseif result ~= "cancelled" then
                Probe.fail("Progress", action, target, t_start, tostring(result))
                logger.err("Legado progress sync failed:", action, target, tostring(result))
            end
        end,
    })
end

function ChapterListing:openMenu()

    local dialog
    local pull_progress_button = {{
        text = table.concat({Icons.FA_THUMB_TACK, " 拉取进度"}),
        callback = function()
            if self.multilines_show_more_text == true then
                MessageBox:notice('章节列表为空')
                return
            end
            UIManager:close(dialog)
            self:syncProgressShow()
        end,
        align = "left",
    }}
    local function change_source()
        UIManager:nextTick(function()
            require("Legado/BookSourceResults"):changeSourceDialog(self.bookinfo, function()
                self:onReturn()
            end)
        end)
    end

    local buttons = {{{
        text = Icons.FA_GLOBE .. " 切换书源",
        callback = function()
            if not NetworkMgr:isConnected() then
                MessageBox:notice("操作失败，请检查网络")
                return
            end
            UIManager:close(dialog)

            local has_origin = H.is_tbl(self.bookinfo) and H.is_str(self.bookinfo.origin) and self.bookinfo.origin ~= ""
            if not has_origin then
                change_source()
                return
            end

            local is_local = Backend:_isLocal()
            local engine_ok = LocalExtension.available()
            if not is_local and not engine_ok then
                change_source()
                return
            end

            local source_name = self.bookinfo.originName
            if not H.is_str(source_name) or source_name == "" then source_name = self.bookinfo.origin end
            local source_name_chars = util.splitToChars(source_name)
            if #source_name_chars > 16 then
                source_name = table.concat(source_name_chars, "", 1, 16) .. "…"
            end

            local source_item = {
                bookSourceUrl = self.bookinfo.origin,
                bookSourceName = self.bookinfo.originName or self.bookinfo.origin,
            }

            local source_dialog
            local action_buttons = {}

            if is_local then
                table.insert(action_buttons, {{
                    text = "设置",
                    callback = function()
                        UIManager:close(source_dialog)
                        require("Legado/BookSourceResults"):showSourceContextMenu(source_item)
                    end,
                }})
            elseif engine_ok then
                table.insert(action_buttons, {{
                    text = "本地测试",
                    callback = function()
                        UIManager:close(source_dialog)
                        LocalExtension.testSource(source_item)
                    end,
                }})
            end

            table.insert(action_buttons, {{
                text = "切换",
                callback = function()
                    UIManager:close(source_dialog)
                    change_source()
                end,
            }})

            source_dialog = ButtonDialog:new{
                title = "书源：" .. source_name,
                buttons = action_buttons,
            }
            UIManager:show(source_dialog)
        end,
        align = "center",
    }, {
        text = Icons.FA_REFRESH .. " 刷新",
        callback = function()
            UIManager:close(dialog)
            self:onRefreshChapters()
        end,
        align = "center",
    }},}
    if Backend:usesLocalTextTransform() then
        table.insert(buttons, {{
            text = Icons.FA_PAINT_BRUSH .. " 净化规则",
            align = "left",
            callback = function()
                UIManager:close(dialog)
                local result, err = Backend:getBookReplaceRules(self.bookinfo)
                if not result then return MessageBox:error(err) end
                if #result.rules == 0 then
                    return MessageBox:notice("本书暂无适用净化规则")
                end
                require("Legado.spore.local.replace_rules").showRules(
                    result.rules, result.dialect, "本书适用规则")
            end,
        }})
    end

    if self.has_volume then
        local all_expanded = true
        for _, item in ipairs(self.raw_toc or {}) do
            if item.has_children and not self.expanded_nodes[item.raw_index] then
                all_expanded = false
                break
            end
        end
        table.insert(buttons, {{
            text = Icons.FA_FOLDER .. " " .. (all_expanded and "折叠目录" or "展开目录"),
            callback = function()
                UIManager:close(dialog)
                if all_expanded then
                    self:collapseAll()
                else
                    self:expandAll()
                end
            end,
            align = "left",
        }})
    end

    if Backend:canPullProgress() then
        table.insert(buttons, pull_progress_button)
    end

    local stream_mode_item =self:getStreamModeItem(function()
        if dialog then UIManager:close(dialog) end
    end)
    if H.is_tbl(stream_mode_item) then
        table.insert(buttons, stream_mode_item)
    end

    table.insert(buttons, {{
        text = Icons.FA_SHARE .. " 跳转章节",
        callback = function()
            UIManager:close(dialog)
            if self.multilines_show_more_text == true then
                MessageBox:notice('章节列表为空')
                return
            end
            if Device.isAndroid() then
                local book_cache_id = self.bookinfo.cache_id
                if not self.all_chapters_count then
                    self.all_chapters_count = Backend:getChapterCount(book_cache_id)
                end
                UIManager:show(SpinWidget:new{
                    value = 1,
                    value_min = 1,
                    value_max = tonumber(self.all_chapters_count) or 10,
                    value_step = 1,
                    value_hold_step = 5,
                    ok_text = "跳转",
                    title_text = "请选择需要跳转的章节：",
                    info_text = "( 点击中间可直接输入数字 )",
                    callback = function(autoturn_spin)
                        local autoturn_spin_value = autoturn_spin and tonumber(autoturn_spin.value)
                        self:onGotoPage(self:getPageNumber(autoturn_spin_value))
                    end
                })
            else
                self:onShowGotoDialog()
            end

        end,
        align = "left",
    }})

    if self.sidebar_mode then
        table.insert(buttons, {{
            text = Icons.FA_BOOK .. " 返回书架",
            align = "left",
            callback = function()
                UIManager:close(dialog)
                self:onClose()
                local library = require("Legado/LibraryView"):getInstance()
                if library.stream_view and UIManager:isWidgetShown(library.stream_view) then
                    library.stream_view.on_return_callback = nil
                    library.stream_view:onClose()
                end
                library:afterCloseReaderUi(function() library:fetchAndShow() end)
            end,
        }})
    end

    local dimen
    if self.title_bar and self.title_bar.left_button and self.title_bar.left_button.image then
        dimen = self.title_bar.left_button.image.dimen
    end
    dialog = ButtonDialog:new{
        title = "目录操作",
        title_align = "left",
        buttons = buttons,
        shrink_unneeded_width = true,
        anchor = dimen and function()
            return dimen
        end or nil,
    }

    UIManager:show(dialog)
end

function ChapterListing:toggleSortMode()
    local book_cache_id = self.bookinfo.cache_id
    local current_sorting_mode = Backend:chapterSortingMode(book_cache_id)
    local new_sorting_mode = (current_sorting_mode == 'ASC') and 'DESC' or 'ASC'

    Backend:HandleResponse(Backend:chapterSortingMode(book_cache_id, new_sorting_mode),
        function()
            self.expanded_nodes = nil
            self:refreshItems(true, true)
        end,
        function(err_msg)
            MessageBox:error('切换排序模式失败: ', err_msg)
        end
    )
end

function ChapterListing:getReaderRouteItem(close_dialog, callback)
    local route = Backend:bookReaderRoute(self.bookinfo.cache_id)
    local labels = { auto = "自动", reader = "文本与图文", comic = "漫画" }
    return {{
        text = string.format("阅读方式: %s", labels[route] or labels.auto),
        callback = function()
            if H.is_func(close_dialog) then close_dialog() end
            local selector
            local function choose(value)
                if selector then UIManager:close(selector) end
                Backend:HandleResponse(Backend:bookReaderRoute(self.bookinfo.cache_id, value), function()
                    MessageBox:notice("阅读方式已更新")
                    if H.is_func(callback) then callback(value) end
                end, function(err_msg)
                    MessageBox:error(err_msg or "设置失败")
                end)
            end
            selector = ButtonDialog:new{
                title = "阅读方式",
                buttons = {
                    {{ text = "自动", callback = function() choose("auto") end }},
                    {{ text = "文本与图文", callback = function() choose("reader") end }},
                    {{ text = "漫画", callback = function() choose("comic") end }},
                },
            }
            UIManager:show(selector)
        end,
        align = "left",
    }}
end

function ChapterListing:getStreamModeItem(close_dialog, callback)
    local book_cache_id = self.bookinfo.cache_id
    if not Backend:isBookTypeComic(book_cache_id) then return end
    return {{
        text = string.format("%s 漫画免缓存", Backend:bookStreamImageView(book_cache_id) and Icons.FA_CHECK_SQUARE or Icons.FA_SQUARE_O),
        callback = function()
            if H.is_func(close_dialog) then close_dialog() end
            UIManager:nextTick(function() ChapterListing.switchStreamMode(book_cache_id, callback) end)
        end,
        align = "left",
    }}
end

function ChapterListing.switchStreamMode(book_cache_id, callback)
    local enabled = Backend:bookStreamImageView(book_cache_id)
    MessageBox:confirm(string.format(
        "当前模式: %s \r\n \r\n缓存模式: 边看边下载。\n缺点：占空间。\n优点：预加载后相对流畅。\r\n \r\n免缓存：不下载图片到磁盘。\n缺点：对网络要求较高且画质缺少优化，需要下载任一章节后才能开启（建议服务端开启图片代理）。\n优点：不占空间。",
        (enabled and '[免缓存]' or '[缓存]')), function(result)
        if result then
            Backend:bookStreamImageView(book_cache_id, not enabled)
            MessageBox:notice("设置成功")
            if H.is_func(callback) then callback() end
        end
    end, {
        ok_text = "切换",
        cancel_text = "取消"
    })
end

return ChapterListing
