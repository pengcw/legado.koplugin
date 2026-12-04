local logger = require("logger")
local util = require("util")
local time = require("ui/time")
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local DocSettings = require("docsettings")
local MessageBox = require("Legado/MessageBox")
local Backend = require("Legado/Backend")
local H = require("Legado/Helper")
local Patcher = require("Legado.patches")
local PlgState = require("Legado/PlgState")
local Env = require("Legado.Helper.Env")
local BookEntry = require("Legado/BookEntry")

local Handlers = {}

local network_paused_channels = {}

local function get_doc_kind(ui)
    local file = ui and ui.document and ui.document.file
    if not file then return nil end
    if ui._legado_doc_file == file and ui._legado_doc_kind ~= nil then
        return ui._legado_doc_kind
    end
    local kind
    if Env.is_legado_chapter_cache(file) then
        kind = "chapter"
    elseif Env.is_legado_skeleton_book(file, ui) then
        kind = "skeleton"
    else
        kind = false
    end
    if kind or (ui.doc_settings and ui.doc_settings.data) then
        ui._legado_doc_file = file
        ui._legado_doc_kind = kind
    end
    return kind
end

local function is_auto_pausable_channel(name)
    return type(name) == "string" and (
        name:match("^PreloadBulk_")
        or name:match("^Preload_")
        or name:match("^cbz_")
    ) ~= nil
end

local function pause_bg_channels(reason)
    local TaskQueue = package.loaded["Legado.task.v2"] or package.loaded["Legado.task.v2.init"]
    if not TaskQueue or type(TaskQueue.getEngineStatus) ~= "function" then return end
    local paused_now = 0
    for ch_name, status in pairs(TaskQueue.getEngineStatus()) do
        if is_auto_pausable_channel(ch_name) and not status.is_paused
                and ((status.active_workers or 0) > 0 or (status.queued_tasks or 0) > 0) then
            TaskQueue.channel(ch_name):pause(reason)
            network_paused_channels[ch_name] = true
            paused_now = paused_now + 1
        end
    end
    if paused_now > 0 then
        logger.info("Legado: auto-paused", paused_now, "background channel(s) on", tostring(reason))
        Backend:notifyFooterTaskStatus()
    end
end

local function resume_bg_channels(reason)
    if next(network_paused_channels) == nil then return end
    local TaskQueue = package.loaded["Legado.task.v2"] or package.loaded["Legado.task.v2.init"]
    if not TaskQueue or type(TaskQueue.getEngineStatus) ~= "function" then
        network_paused_channels = {}
        return
    end
    local existing = TaskQueue.getEngineStatus()
    local resumed_now = 0
    for ch_name in pairs(network_paused_channels) do
        network_paused_channels[ch_name] = nil
        if existing[ch_name] and existing[ch_name].is_paused then
            TaskQueue.channel(ch_name):resume()
            resumed_now = resumed_now + 1
        end
    end
    if resumed_now > 0 then
        logger.info("Legado: auto-resumed", resumed_now, "background channel(s) on", tostring(reason))
        Backend:notifyFooterTaskStatus()
    end
end

local function return_to_filemanager(ui)
    local file = ui.document.file
    if get_doc_kind(ui) == "chapter" then
        ui:setLastDirForFileBrowser(Env.getFullBookCacheOutputDir(Backend:getSettings()))
        file = nil
    end
    ui:onClose()
    PlgState._entry_path = nil
    ui:showFileManager(file)
end

function Handlers:readerEventRules(parent_ref)
    if not parent_ref.ui or parent_ref.ui.name ~= "ReaderUI" then return end
    local function matches(ui)
        return get_doc_kind(ui) == "chapter"
    end
    local function legadoReader(ui)
        local kind = get_doc_kind(ui)
        return kind == "chapter" or kind == "skeleton"
    end
    local function boundary(ui, direction)
        local library_obj = require("Legado/LibraryView"):getInstance()
        if library_obj then
            if Backend:enforceRateLimit(PlgState.last_page_turn_time, 80) then return end
            PlgState.last_page_turn_time = time.now()
            local document = ui.document
            UIManager:nextTick(function()
                if ui.document ~= document then return end
                library_obj:ReaderUIEventCallback(direction, ui)
            end)
        elseif direction == "prev" then
            parent_ref:openLibraryView()
        else
            UIManager:nextTick(function() parent_ref:openLibraryView() end)
        end
    end
    return {
        onHome = {
            mode = "exclusive",
            matches = matches,
            run = return_to_filemanager,
        },
        onStartOfBook = {
            mode = "exclusive",
            matches = matches,
            run = function(ui) boundary(ui, "prev") end,
        },
        onEndOfBook = {
            mode = "exclusive",
            matches = matches,
            run = function(ui) boundary(ui, "next") end,
        },
        onShowToc = {
            mode = "exclusive",
            matches = legadoReader,
            run = function() parent_ref:onShowLegadoToc() end,
        },
        onLegadoReview = {
            mode = "exclusive",
            matches = legadoReader,
            run = function(_, event)
                require("Legado.spore.local.review_viewer").show(event.args[1])
            end,
        },
        onPageUpdate = {
            mode = "after",
            matches = function(ui) return get_doc_kind(ui) == "skeleton" end,
            run = function(ui, event)
                ui._legado_last_virtual_toc_idx = require("Legado.Skeleton.Book"):onPageUpdate(
                    ui, event.args[1], ui._legado_last_virtual_toc_idx)
            end,
        },
        onReaderReady = {
            mode = "after",
            matches = function() return true end,
            run = function(ui, event)
                parent_ref:applyReaderReady(event.args[1])
                local kind = get_doc_kind(ui)
                if kind == false then
                    ui._legado_event_bypass = true
                    return
                end
                if kind and ui.view and ui.view.footer
                        and ui.view.footer.addAdditionalFooterContent
                        and not ui._legado_footer_status_fn then
                    ui._legado_footer_status_fn = function()
                        if Patcher.is_enabled == false then return nil end
                        if Backend:getSettings().show_footer_task_status ~= true then return nil end
                        local ch = PlgState:readingChapter()
                        local book = PlgState:currentSelectedBook()
                        local book_id = (ch and ch.book_cache_id) or (book and book.cache_id)
                        if not book_id then return nil end
                        return require("Legado.task.QueueStatus").formatBookFooterStatus(book_id)
                    end
                    ui.view.footer:addAdditionalFooterContent(ui._legado_footer_status_fn)
                    if ui.view.footer.maybeUpdateFooter then
                        ui.view.footer:maybeUpdateFooter()
                    end
                end
            end,
        },
        onCloseDocument = {
            mode = "before",
            matches = legadoReader,
            run = function(ui)
                local doc = ui.document
                if ui._legado_footer_status_fn and ui.view and ui.view.footer
                        and ui.view.footer.removeAdditionalFooterContent then
                    ui.view.footer:removeAdditionalFooterContent(ui._legado_footer_status_fn)
                    ui._legado_footer_status_fn = nil
                end
                local refresh = package.loaded["Legado.Skeleton.Refresh"]
                if refresh and doc then refresh:cancelForDocument(doc) end
                ui._legado_last_virtual_toc_idx = nil
                ui._legado_doc_kind = nil
                ui._legado_doc_file = nil
                PlgState:entrySource(nil)
                PlgState:readerUiVisible(false)
                if not ui._ref_legado_wrapped and doc and doc.file then
                    require("readhistory"):removeItemByPath(doc.file)
                end
            end,
        },
        onDocSettingsLoad = {
            mode = "after",
            matches = function(_, event)
                local document = event.args[2]
                return document and (Env.is_legado_chapter_cache(document.file)
                    or parent_ref:isSkeletonEpub(document.file))
            end,
            run = function(_, event)
                parent_ref:applyReaderDocSettings(event.args[1], event.args[2])
            end,
        },
    }
end

function Handlers:register(parent_ref)

    function parent_ref:onShowLegadoLibraryView()
        PlgState._entry_path = nil
        local library_obj = require("Legado/LibraryView"):getInstance()
        if not library_obj then return true end

        if self.ui and self.ui.document then
            library_obj:afterCloseReaderUi(function()
                library_obj:fetchAndShow()
            end)
        else
            library_obj:fetchAndShow()
        end
        return true
    end

    function parent_ref:_loadBookFromManager(file, undoFileOpen, book_cache_id)
        local loading_msg = MessageBox:info("前往最近阅读章节...", 3)

        if not book_cache_id then
            book_cache_id = DocSettings:open(file):readSetting("book_cache_id")
        end

        if not book_cache_id then
            local ok, lnk_conf = pcall(Backend.getLuaConfig, Backend, file)
            if ok and lnk_conf then
                book_cache_id = lnk_conf:readSetting("book_cache_id")
            end
        end

        if not H.is_str(book_cache_id) then
            UIManager:close(loading_msg)
            PlgState._entry_path = nil
            if undoFileOpen then return undoFileOpen(file) end
            PlgState:entrySource(nil)
            return MessageBox:error("无法识别骨架 EPUB 入口")
        end

        local library_obj = require("Legado/LibraryView"):getInstance()
        if not library_obj then
            logger.warn("loadLastReadChapter LibraryView instance not loaded")
            UIManager:close(loading_msg)
            MessageBox:error("加载书架失败")
            return
        end

        local bookinfo = Backend:getBookInfoCache(book_cache_id)
        if not (H.is_tbl(bookinfo) and H.is_num(bookinfo.durChapterIndex)) then
            UIManager:close(loading_msg)
            self:onShowLegadoLibraryView()
            MessageBox:notice("书籍不存在于当前激活书架或已被删除")
            return
        end

        local onReturnCallBack = function()
        end

        PlgState:chapterDirection("nil")
        library_obj:refreshBookTocWidget(bookinfo, onReturnCallBack)
        PlgState:currentSelectedBook({cache_id = book_cache_id})

        library_obj:openLastReadChapter(bookinfo)
        UIManager:close(loading_msg)
        return true
    end

    function parent_ref:onShowLegadoToc(book_cache_id)
        local library_obj = require("Legado/LibraryView"):getInstance()
        if not library_obj then
            logger.warn("ShowLegadoToc LibraryView instance not loaded")
            return true
        end

        if not book_cache_id then
            book_cache_id = library_obj:getReadingBookId()
        end
        if not book_cache_id then
            logger.warn("ShowLegadoToc book_cache_id not obtained")
            return true
        end

        local bookinfo = Backend:getBookInfoCache(book_cache_id)
        if not (H.is_tbl(bookinfo) and H.is_num(bookinfo.durChapterIndex)) then
            MessageBox:error('书籍不存在于当前激活书架或已被删除')
            return true
        end

        library_obj:showBookTocDialog(bookinfo)
        return true
    end

    function parent_ref:onShowLegadoDiscovery()
        if not Backend:canUseBookDiscovery() then
            MessageBox:notice("当前模式不支持")
            return true
        end
        require("Legado/LibraryView"):getInstance():openSearchBooksDialog()
        return true
    end

    function parent_ref:onShowLegadoSearch()
        if not Backend:canUseBookDiscovery() then
            MessageBox:notice("当前模式不支持")
            return true
        end
        local def_search_input
        local doc_props = self.ui and self.ui.doc_settings
            and type(self.ui.doc_settings.data) == "table" and self.ui.doc_settings.data.doc_props
        if doc_props then
            def_search_input = doc_props.authors or doc_props.title
        end

        require("Legado/SearchExplore").open(function()
            if self.library_view then self.library_view:fetchAndShow() end
        end, { open_search = true, search_input = def_search_input })

        return true
    end

    function parent_ref:onShowLegadoQueueStatus()
        local in_reader = (self.ui and self.ui.document ~= nil)
        require("Legado.task.QueueStatus"):show({ half_width = in_reader })
        return true
    end

    function parent_ref:onSuspend()
        pause_bg_channels("suspend")
        Backend:shutdownLocalWorker("suspend")
        Backend:closeDbManager()
    end

    function parent_ref:onNetworkDisconnected()
        pause_bg_channels("network_disconnected")
    end

    function parent_ref:onNetworkConnected()
        resume_bg_channels("network_connected")
    end

    function parent_ref:onResume()
        if next(network_paused_channels) == nil then return end
        if NetworkMgr and NetworkMgr:isConnected() then
            resume_bg_channels("resume_online")
        end
    end

    function parent_ref:onScreenResize(_)
        local library = package.loaded["Legado/LibraryView"]
        local library_obj = library and library.instance
        if library_obj then
            if library_obj.invalidateBookShelf then
                library_obj:invalidateBookShelf()
            elseif library_obj.book_shelf then
                library_obj.book_shelf:onClose()
                library_obj.book_shelf = nil
            end
            if library_obj.book_toc then
                library_obj.book_toc = nil
            end
        end
    end

    function parent_ref:openFile(file, kind, entry_settings)
        if not H.is_str(file) then return end
        local function open_regular_file(file_path)
            local ReaderUI = require("apps/reader/readerui")
            local show_reader = ReaderUI._legado_wrapped or ReaderUI.showReader
            UIManager:broadcastEvent(Event:new("SetupShowReader"))
            show_reader(ReaderUI, file_path, nil, true)
        end
        if not kind then kind, entry_settings = BookEntry.identify(file) end
        if not kind then
            PlgState._entry_path = nil
            open_regular_file(file)
            return
        end
        local settings = Backend:getSettings()
        local fallback = kind == "epub" and settings and settings.chapter_mode == false and open_regular_file or nil
        local store = require("Legado.Skeleton.BookStore")
        local entry, entry_err = BookEntry.resolve(file, kind == "epub", kind, entry_settings)
        if not entry then
            PlgState._entry_path = nil
            PlgState:entrySource(nil)
            if fallback then return fallback(file) end
            return MessageBox:error(kind == "epub" and "无法识别骨架 EPUB 入口" or entry_err)
        end
        if kind == "epub" then
            local active, unavailable = store:location(entry.book_cache_id)
            if unavailable then
                MessageBox:confirm("原骨架位置不可用：" .. unavailable .. "\n改用此位置？\n" .. file, function(confirmed)
                    if not confirmed then return end
                    local path, err = store:relocateEpub(entry.book_cache_id, file)
                    if not path then return MessageBox:error(err) end
                    self:openFile(path)
                end)
                return true
            end
            if active and active ~= file then file, entry_settings = active, nil end
            entry = BookEntry.resolve(file, false, kind, entry_settings)
            if not entry then return MessageBox:error("无法恢复骨架 EPUB 入口") end
        end
        local previous = file
        local repair_error
        file, repair_error = BookEntry.repair(entry)
        if repair_error then MessageBox:notice(repair_error) end
        PlgState._entry_path = (not settings or settings.chapter_mode ~= false) and file or nil
        PlgState:entrySource("filemanager")
        local ok, err = pcall(function()
            if entry.kind == "epub" then
                if previous ~= file then
                    local path, reason = store:relocateEpub(entry.book_cache_id, file)
                    if not path then return MessageBox:error(reason) end
                else
                    store:location(entry.book_cache_id, file)
                end
            else
                store:htmlPaths(entry.book_cache_id, file)
            end
            self:_loadBookFromManager(file, fallback, entry.book_cache_id)
        end)
        if not ok then
            PlgState._entry_path = nil
            PlgState:entrySource(nil)
            logger.err("fail to open file:", err)
        end
        return true
    end

    function parent_ref:genMainMenuItems(_)
        return {
            text = "Legado",
            sorting_hint = "search",
            help_text = "连接 Legado 书库",
            sub_item_table = {
                {
                    text = "打开书架",
                    callback = function()
                        self:openLibraryView()
                    end,
                }, {
                    text = "搜索发现",
                    callback = function()
                        require("Legado/SearchExplore").open(function()
                            if self.library_view then self.library_view:fetchAndShow() end
                        end)
                    end,
                }, {
                    text = "插件设置",
                    sub_item_table_func = function()
                        return require("Legado/SettingsMenu").getItems()
                    end,
                }, {
                    text = "本地解析",
                    enabled_func = function()
                        local engine_status = require("Legado/LocalExtension").status(true)
                        return engine_status.any_file and engine_status.usable
                    end,
                    sub_item_table_func = function()
                        local item = require("Legado/SettingsMenu").getLocalExtensionItem()
                        return item and item.sub_item_table or {}
                    end,
                }, {
                    text = "缓存维护",
                    sub_item_table_func = function()
                        return {
                            {
                                text = "书籍缓存",
                                callback = function()
                                    require("Legado/BookCacheMgr"):open()
                                end,
                            },
                            {
                                text = "刷新书籍样式",
                                keep_menu_open = true,
                                separator = true,
                                callback = function()
                                    local ok, err = require("Legado/EpubHelper").refreshStyles()
                                    if not ok then
                                        MessageBox:error("刷新样式失败：" .. tostring(err))
                                        return
                                    end
                                    MessageBox:info("样式已刷新。", 3)
                                end,
                            },
                            {
                                text = "任务队列",
                                keep_menu_open = true,
                                callback = function()
                                    self:onShowLegadoQueueStatus()
                                end,
                            },
                            {
                                text = "压缩数据库",
                                keep_menu_open = true,
                                callback = function()
                                    local FS = require("Legado.Helper.FS")
                                    local TaskProg = require("Legado.task.Progress")
                                    local old_size = Backend:getDBFileSize()
                                    local formatted_old = FS.formatFileSize(old_size)
                                    MessageBox:confirm(
                                        string.format("当前数据库大小为：%s\n\n是否确认压缩数据库？", formatted_old),
                                        function(result)
                                            if result then
                                                Backend:shutdownLocalWorker("vacuum")
                                                TaskProg.loading("压缩中...", function()
                                                    return Backend:vacuumDatabase()
                                                end, function(state, response)
                                                    if state == true then
                                                        Backend:HandleResponse(response, function(data)
                                                            local old_str = FS.formatFileSize(data.old_size)
                                                            local new_str = FS.formatFileSize(data.new_size)
                                                            MessageBox:info(string.format("数据库压缩完成！\n压缩前: %s\n压缩后: %s", old_str, new_str))
                                                        end, function(err_msg)
                                                            MessageBox:error("压缩失败：", tostring(err_msg))
                                                        end)
                                                    end
                                                end)
                                            end
                                        end
                                    )
                                end,
                            },
                            {
                                text = "清除服务认证",
                                keep_menu_open = true,
                                callback = function()
                                    if Backend:clearAuthState() then
                                        MessageBox:success("当前服务端的登录状态已清除！")
                                    else
                                        MessageBox:notice("当前服务端无需清理登录 Token")
                                    end
                                end,
                            },
                        }
                    end,
                }, {
                    text = "关于",
                    keep_menu_open = true,
                    callback = function()
                        local ok_ver, ver = pcall(function()
                            return require("Legado/Update"):getCurrentVersion()
                        end)
                        local version_str = (ok_ver and type(ver) == "string" and ver ~= "") and ("v" .. ver) or "未知"
                        local ok_ext, ext = pcall(function()
                            return require("Legado/LocalExtension").status(true)
                        end)
                        local ext_str = (ok_ext and ext and ext.usable and ext.version)
                            and ("v" .. tostring(ext.version))
                            or "未安装"
                        local Icons = require("Legado.res.icons")
                        local ffiUtil = require("ffi/util")
                        local about_txt = [[
「清风不识字，何故乱翻书」

版本：%4   ·   本地扩展：%5
项目：github.com/pengcw/legado.koplugin

全功能 Legado 插件，让云端书籍像本地书一样融入 KOReader，
专注提升老墨水屏与受限设备的网文阅读体验。

使用说明
· 服务端：支持安卓阅读、Reader3 与轻阅读（QRead）同步书架和书源。
· 本地模式：无需服务端，本机即可独立完成书源解析、搜索发现与阅读。
· 离线阅读：支持分章/整本缓存与后台预载，已缓存内容可断网阅读。

章节图标
%1 可下载    %2 已阅读    %3 书签

注：本插件仅为阅读工具，不提供任何书籍内容与书源。]]
                        about_txt = ffiUtil.template(
                            about_txt,
                            Icons.FA_DOWNLOAD,
                            Icons.FA_CHECK_CIRCLE,
                            Icons.FA_THUMB_TACK,
                            version_str,
                            ext_str
                        )
                        local TextViewer = require("ui/widget/textviewer")
                        local viewer
                        viewer = TextViewer:new{
                            title = "关于插件",
                            text = about_txt,
                            justified = false,
                            add_default_buttons = false,
                            buttons_table = {
                                {
                                    {
                                        text = "检查更新",
                                        callback = function()
                                            UIManager:close(viewer)
                                            UIManager:nextTick(function()
                                                Backend:checkOta(true)
                                            end)
                                        end,
                                    },
                                    {
                                        text = "关闭",
                                        callback = function()
                                            UIManager:close(viewer)
                                        end,
                                    },
                                },
                            },
                        }
                        UIManager:show(viewer)
                    end,
                },
            },
        }
    end

    if parent_ref.ui and parent_ref.ui.name == "ReaderUI" then

        function parent_ref:initializeFromReaderUI(document, menu_items)
            if not (document and menu_items) then return end
            if not (get_doc_kind(self.ui) or parent_ref:isCachePath(document.file)) then
                return
            end
            menu_items.book_status = nil
            menu_items.book_info = nil
            if menu_items.filemanager then
                menu_items.filemanager.callback = function()
                    if not (self.ui and self.ui.menu and self.ui.document) then return end
                    self.ui.menu:onTapCloseMenu()
                    return_to_filemanager(self.ui)
                end
            end
            if menu_items.table_of_contents then
                menu_items.table_of_contents.callback = function()
                    if not (self.ui and self.ui.handleEvent) then return end
                    self.ui:handleEvent(Event:new("ShowLegadoToc"))
                end
            end

            local function build_sub_items()
                local settings = Backend:getSettings()
                local library_obj = require("Legado/LibraryView"):getInstance()
                local book_cache_id = library_obj:getReadingBookId()
                local is_comic = book_cache_id and Backend:isBookTypeComic(book_cache_id)

                local sub_items = {}

                if is_comic then
                    table.insert(sub_items, {
                        text = "漫画免缓存",
                        keep_menu_open = true,
                        checked_func = function()
                            local b_id = library_obj:getReadingBookId() or book_cache_id
                            return b_id ~= nil and Backend:bookStreamImageView(b_id)
                        end,
                        callback = function()
                            MessageBox:info("不缓存在线获取内容\n <长按切换选项>")
                        end,
                        hold_callback = function(menu_def)
                            local b_id = library_obj:getReadingBookId() or book_cache_id
                            if not b_id then return end
                            local ChapterListing = require("Legado/ChapterListing")
                            ChapterListing.switchStreamMode(b_id, function()
                                if menu_def and menu_def.updateItems then menu_def:updateItems() end
                                local reading_chapter = PlgState:readingChapter()
                                if reading_chapter then
                                    library_obj:loadAndRenderChapter(reading_chapter)
                                end
                            end)
                        end,
                    })
                end

                table.insert(sub_items, {
                    text = "提取资源",
                    callback = function()
                        if self.ui.menu then self.ui.menu:onTapCloseMenu() end
                        require("Legado.BookDownload").showResources(self.ui)
                    end,
                })

                table.insert(sub_items, {
                    text = "重新下载本章",
                    separator = is_comic,
                    callback = function()
                        self:onRefreshLegadoChapter()
                    end,
                })

                if Backend:canSyncProgress() then
                    table.insert(sub_items, {
                        text = "自动上传进度",
                        keep_menu_open = true,
                        help_text = "阅读时，自动上传阅读进度",
                        checked_func = function() return settings.sync_reading == true end,
                        hold_callback = function(menu_def)
                            require("Legado/SettingsMenu").toggleSyncReading(settings)
                            if menu_def and menu_def.updateItems then menu_def:updateItems() end
                        end,
                        callback = function()
                            MessageBox:info("阅读时，自动上传阅读进度\n <长按切换选项>")
                        end,
                    })

                    table.insert(sub_items, {
                        text = "立即上传进度",
                        callback = function()
                            local reading_chapter = PlgState:readingChapter()
                            if reading_chapter then
                                local toc_obj = library_obj:getBookTocWidget()
                                if toc_obj then
                                    toc_obj:syncProgressShow(reading_chapter)
                                end
                            else
                                MessageBox:error("上传进度失败: 没有获取到当前章节")
                            end
                        end,
                    })
                end

                table.insert(sub_items, {
                    text = "返回书架",
                    separator = true,
                    callback = function()
                        local library = require("Legado/LibraryView"):getInstance()
                        if library then library:fetchAndShow() end
                    end,
                })

                return sub_items
            end

            menu_items.Legado_reader_ui_menu = {
                text = "Legado 选项",
                sorting_hint = "search",
                sub_item_table_func = build_sub_items,
            }
        end

        function parent_ref:onRefreshLegadoChapter()
            if PlgState:readerUiVisible() ~= true then
                MessageBox:error("操作失败: 仅支持 Legado 章节")
                return true
            end
            local ReadingFlow = require("Legado.ReadingFlow")
            return ReadingFlow:refreshCurrentChapter({
                on_success = function()
                    MessageBox:notice("本章刷新成功")
                end,
                on_error = function(err_msg)
                    MessageBox:error("刷新失败: " .. tostring(err_msg))
                end
            })
        end

        function parent_ref:applyReaderDocSettings(doc_settings, document)
            if not (doc_settings and doc_settings.data and document) then
                return
            end
            if Env.is_legado_chapter_cache(document.file) then

                local directory, file_name = util.splitFilePathName(document.file)
                local _, extension = util.splitFileNameSuffix(file_name or "")
                if not (directory and file_name and directory ~= "" and file_name ~= "") then
                    return
                end
                Patcher.readui_starting(self.ui)
                local document_is_new = (document.is_new == true) or doc_settings:readSetting("doc_props") == nil
                if document_is_new then
                    doc_settings:saveSetting("legado_doc_is_new", true)
                end

                local library_obj = require("Legado/LibraryView"):getInstance()
                local shared_meta_data = library_obj:getSharedMetaData(directory)

                if H.is_tbl(shared_meta_data) and H.is_tbl(shared_meta_data.data) then
                    local summary = doc_settings.data.summary
                    local persisted_settings_keys = require("Legado.res.metadata")
                    local book_defaults_data = shared_meta_data.data
                    if util.fileExists(shared_meta_data.file) then
                        for k in pairs(persisted_settings_keys) do
                            doc_settings.data[k] = util.tableDeepCopy(book_defaults_data[k])
                        end
                    else
                        for k, v in pairs(book_defaults_data) do
                            if persisted_settings_keys[k] then
                                doc_settings.data[k] = util.tableDeepCopy(v)
                            end
                        end
                    end
                    doc_settings.data.doc_path = document.file
                    doc_settings.data.summary = doc_settings.data.summary or summary
                end

                if extension == 'txt' then
                    doc_settings.data.txt_preformatted = 0
                    doc_settings.data.style_tweaks = doc_settings.data.style_tweaks or {}
                    doc_settings.data.style_tweaks.paragraph_whitespace_half = true
                    doc_settings.data.style_tweaks.paragraphs_indent = true
                    doc_settings.data.css = "./data/fb2.css"
                end

            elseif parent_ref:isSkeletonEpub(document.file) and doc_settings.data then
                Patcher.readui_starting(self.ui)
                local had_alternative_toc = doc_settings.data.alternative_toc == true
                doc_settings.data.provider = "legado"
                doc_settings.data.alternative_toc = false
                if had_alternative_toc and document.invalidateCacheFile then
                    document:invalidateCacheFile()
                end
            end
        end

        function parent_ref:onSaveSettings()
            if not (self.ui and self.ui.doc_settings) then return end
            local kind = get_doc_kind(self.ui)
            if kind == false then return end
            local filepath = self.ui.document and self.ui.document.file or self.ui.doc_settings:readSetting("doc_path")

            if kind == "chapter" or (kind == nil and Env.is_legado_chapter_cache(filepath)) then
                local directory = util.splitFilePathName(filepath)
                if not directory or directory == "" then return end

                if type(self.ui.doc_settings.data) == 'table' then
                    local persisted_settings_keys = require("Legado.res.metadata")
                    local library_obj = require("Legado/LibraryView"):getInstance()
                    local shared_meta_data = library_obj:getSharedMetaData(directory)

                    if H.is_tbl(shared_meta_data) and H.is_tbl(shared_meta_data.data) then
                        local is_updated
                        local doc_settings_data = self.ui.doc_settings.data
                        for k in pairs(persisted_settings_keys) do
                            local v = doc_settings_data[k]
                            if not H.deep_equal(shared_meta_data.data[k], v) then
                                shared_meta_data.data[k] = util.tableDeepCopy(v)
                                is_updated = true
                            end
                        end
                        if H.is_tbl(shared_meta_data.data) and not H.is_tbl(shared_meta_data.data.bookinfo) then
                                local book_id = library_obj:getReadingBookId()
                                if H.is_str(book_id) then
                                    local bookinfo = Backend:getBookInfoCache(book_id)
                                    if H.is_tbl(bookinfo) then
                                        shared_meta_data.data.bookinfo = {
                                                book_cache_id = book_id,
                                                title = bookinfo.name,
                                                authors  = bookinfo.author,
                                                description = bookinfo.intro,
                                        }
                                        is_updated = true
                                    end
                                end
                        end

                        if is_updated == true and H.is_func(shared_meta_data.flush) then
                            shared_meta_data:flush()
                        end

                        local doc_props = doc_settings_data.doc_props
                        if H.is_tbl(doc_props) and not H.is_num(doc_props.chapters_index) then
                            local reading_chapter = PlgState:readingChapter()
                            if H.is_tbl(reading_chapter) and reading_chapter.chapters_index then
                                self.ui.doc_settings.data.doc_props.chapters_index = reading_chapter.chapters_index
                            end
                        end
                    end
                end
            elseif (kind == "skeleton" or (kind == nil and parent_ref:isSkeletonEpub(filepath, self.ui)))
                    and type(self.ui.doc_settings.data) == "table" then
                self.ui.doc_settings.data.provider = "legado"
            end
        end

        function parent_ref:applyReaderReady(doc_settings)
            if not (doc_settings and doc_settings.data and self.ui and self.view) then return end

            local kind = get_doc_kind(self.ui)
            if not kind then
                PlgState._entry_path = nil
                PlgState:readerUiVisible(false)
                PlgState:readingMode(nil)
                PlgState:clearReadingRoute()
                return
            end
            PlgState:readingMode(kind == "skeleton" and "full_book" or "chapter_mode")
            Patcher.readui_runtime(self.ui)
            PlgState:readerUiVisible(true)
        end

        function parent_ref:onCloseWidget()
            if PlgState:readerUiVisible() == true and get_doc_kind(self.ui) then
                PlgState:readerUiVisible(false)
            end
        end

        function parent_ref:afterReaderReady(ui_ref)
            Patcher.finishHistory(ui_ref)
            local after_open = PlgState:afterReadUiOpenCallback()
            local is_chapter_open = after_open and not PlgState:isFullBookMode()
            if after_open then
                UIManager:nextTick(after_open)
                if not is_chapter_open then return end
            end

            local kind = get_doc_kind(ui_ref)
            if not is_chapter_open and kind ~= "chapter" then return end

            if kind == "skeleton" then return end
            local library_obj = require("Legado/LibraryView"):getInstance()
            if library_obj then
                local reading_chapter = PlgState:readingChapter()
                if reading_chapter then
                    UIManager:nextTick(function()
                        Backend:after_reader_chapter_show(reading_chapter)
                    end)
                end
            end
        end

        parent_ref.ui:registerPostInitCallback(function()
            Patcher.beginHistory(parent_ref.ui)
        end)
        if H.is_func(parent_ref.ui.registerPostReaderReadyCallback) then
            parent_ref.ui:registerPostReaderReadyCallback(function()
                parent_ref:afterReaderReady(parent_ref.ui)
            end)
        elseif H.is_func(parent_ref.ui.registerPostReadyCallback) then
            parent_ref.ui:registerPostReadyCallback(function()
                parent_ref:afterReaderReady(parent_ref.ui)
            end)
        end
    end
end

return Handlers
