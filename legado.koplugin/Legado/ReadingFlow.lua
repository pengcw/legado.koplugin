local logger = require("logger")
local util = require("util")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local DocSettings = require("docsettings")
local Backend = require("Legado/Backend")
local Store = require("Legado.Skeleton.BookStore")
local Reader = require("Legado.Skeleton.Reader")
local SkeletonBook = require("Legado.Skeleton.Book")
local H = require("Legado/Helper")
local PlgState = require("Legado/PlgState")
local MessageBox = require("Legado/MessageBox")
local TaskProg = require("Legado.task.Progress")
local TaskQueue = require("Legado.task.v2")
local ReaderUI = require("apps/reader/readerui")

local ReadingFlow = {}

local function skeleton_supported()
    return Store:isSupported()
end

local function can_use_skeleton()
    local settings = Backend:getSettings()
    return settings ~= nil and settings.chapter_mode == false and skeleton_supported()
end

function ReadingFlow:isFullBookMode(item, options)
    if not can_use_skeleton() then return false end
    if options and options.mode == "full_book" then return true end
    if options and options.mode == "chapter_mode" then return false end
    if H.is_tbl(item) and (item.is_virtual_epub == true
            or (item.cacheFilePath and item.cacheFilePath:match("%.epub$"))) then
        return true
    end
    if not H.is_tbl(item) then return false end
    local book_cache_id = item.cache_id or item.book_cache_id
    if book_cache_id then
        local container = PlgState:readingRoute(book_cache_id)
        if container then return container == "skeleton" end
        local override = Backend:bookReaderRoute(book_cache_id)
        if override == "comic" then return false end
        if override == "reader" then return true end
    end
    local type_source = item
    if book_cache_id and item.btype == nil and item.type == nil and item.cacheExt == nil then
        type_source = book_cache_id
    end
    return Backend:bookContentType(type_source) == "reader"
end

ReadingFlow.isSkeletonEnabled = ReadingFlow.isFullBookMode

function ReadingFlow:resolveRoute(bookinfo, chapter, options)
    options = options or {}
    local book_cache_id = chapter.book_cache_id
    local settings = Backend:getSettings()
    local chapter_mode = not settings or settings.chapter_mode ~= false
    if options.mode == "full_book" then
        return not chapter_mode and skeleton_supported() and "skeleton" or "legacy", "explicit"
    end
    if options.mode == "chapter_mode" then return "legacy", "explicit" end
    if not chapter_mode and (chapter.is_virtual_epub == true
            or (chapter.cacheFilePath and chapter.cacheFilePath:match("%.epub$"))) then
        return "skeleton", "document"
    end
    local container, session_source = PlgState:readingRoute(book_cache_id)
    if container then
        if chapter_mode and container == "skeleton" then return "legacy", "setting" end
        return container, session_source or "session"
    end

    local route = Backend:bookReaderRoute(book_cache_id)
    local source = "user_override"
    if route == "auto" then
        route = Backend:bookContentType(bookinfo)
        source = route == "unknown" and "default" or "declared"
    end
    if route == "comic" then
        return Backend:bookStreamImageView(book_cache_id) and "stream" or "legacy", source
    end
    if route == "reader" and can_use_skeleton() then return "skeleton", source end
    return "legacy", source
end

function ReadingFlow:openBook(chapter, options)
    options = options or {}
    local on_error = options.on_error or function(msg) MessageBox:error(msg) end
    if not (H.is_tbl(chapter) and chapter.book_cache_id) then
        return on_error("章节数据无效")
    end

    local bookinfo = Backend:getBookInfoCache(chapter.book_cache_id)
    if not H.is_tbl(bookinfo) then return on_error("书籍数据无效") end
    local open_generation = SkeletonBook:beginOpenIntent()
    local container, source = self:resolveRoute(bookinfo, chapter, options)
    if container == "skeleton" then
        local cached = Backend:getCacheChapterFilePath(chapter, true)
        local path = cached and cached.cacheFilePath
        if H.is_str(path) and path:lower():match("%.cbz$") and util.fileExists(path) then
            container, source = "legacy", "chapter_fallback"
        elseif not (H.is_str(path) and util.fileExists(path))
                and not Store:isUsable(Store:location(chapter.book_cache_id), chapter.book_cache_id)
                and not Store:hasCachedChapter(chapter.book_cache_id) then
            return self:_openLegacyBook(bookinfo, chapter, options, function(ready)
                if SkeletonBook._open_generation ~= open_generation then return end
                return self:openBook(ready, options)
            end)
        end
    end
    PlgState:readingRoute(chapter.book_cache_id, container, source)
    PlgState:readingMode(container == "skeleton" and "full_book" or "chapter_mode")

    if container == "skeleton" then
        return SkeletonBook:openBook(bookinfo, chapter, options, open_generation)
    end
    if container == "stream" then
        local parent_view = options.parent_view
        if parent_view and H.is_func(parent_view.openStreamImageView) then
            return parent_view:openStreamImageView(chapter, options)
        end
        PlgState:readingRoute(chapter.book_cache_id, "legacy", "capability_fallback")
    end
    return self:_openLegacyBook(bookinfo, chapter, options)
end

function ReadingFlow:_openLegacyBook(bookinfo, chapter, options, on_ready)
    if chapter.is_virtual_epub or (H.is_str(chapter.cacheFilePath) and chapter.cacheFilePath:lower():match("%.epub$")) then
        local normalized = {}
        for key, value in pairs(chapter) do normalized[key] = value end
        if H.is_str(normalized.cacheFilePath) and normalized.cacheFilePath:lower():match("%.epub$") then
            normalized.cacheFilePath = nil
        end
        normalized.is_virtual_epub = nil
        chapter = normalized
    end
    local parent_view = options.parent_view
    local on_error = options.on_error or function(msg) MessageBox:error(msg) end
    local generation = SkeletonBook._open_generation
    local function show(ch)
        if on_ready then return on_ready(ch) end
        if parent_view and parent_view.showReaderUI then return parent_view:showReaderUI(ch) end
    end

    local cache_chapter = Backend:getCacheChapterFilePath(chapter)
    if cache_chapter and cache_chapter.cacheFilePath and util.fileExists(cache_chapter.cacheFilePath) then
        return show(cache_chapter)
    end

    if not NetworkMgr:isConnected() then
        return on_error("本章尚未缓存，请连接网络后重试")
    end

    local preload_task = PlgState._preload_task
    if preload_task and not (type(preload_task.is_done) == "function" and preload_task:is_done())
            and preload_task._book_cache_id == chapter.book_cache_id
            and H.is_tbl(preload_task._pending_chapter_indexes)
            and preload_task._pending_chapter_indexes[chapter.chapters_index] then
        local target_idx = chapter.chapters_index
        if preload_task._prioritize_chapter then preload_task._prioritize_chapter(target_idx) end
        local function format_wait_msg(prog)
            if prog and prog.total and prog.total > 0 then
                return string.format("正在等待后台预读 (%d/%d)", prog.done or 0, prog.total)
            end
            return "正在等待后台预读"
        end
        local detached = false
        local initial_prog = preload_task._chapter_progress and preload_task._chapter_progress[target_idx]
        local spinner = TaskProg.showSpinner(format_wait_msg(initial_prog), {
            dismissable = true,
            dismiss_callback = function() detached = true end,
        })
        local function finish_wait(fn)
            if detached then return end
            detached = true
            if spinner then spinner:close(); spinner = nil end
            if SkeletonBook._open_generation == generation and fn then fn() end
        end
        preload_task:on("chapter_progress", function(info)
            if detached or not info or info.chapters_index ~= target_idx then return end
            if spinner and spinner.setMessage then spinner:setMessage(format_wait_msg(info)) end
        end)
        preload_task:on("chapter_done", function(res)
            if detached or not (H.is_tbl(res) and H.is_tbl(res.chapter) and res.chapter.chapters_index == target_idx) then return end
            finish_wait(function()
                res.chapter.cacheFilePath = res.cacheFilePath or res.chapter.cacheFilePath
                show(res.chapter)
            end)
        end)
        preload_task:on("chapter_failed", function(info)
            if detached or not (H.is_tbl(info) and H.is_tbl(info.chapter) and info.chapter.chapters_index == target_idx) then return end
            finish_wait(function() on_error(info.err or "后台预读失败，请重试") end)
        end)
        preload_task:on("done", function()
            if detached then return end
            local ready = Backend:getCacheChapterFilePath(chapter)
            if ready and ready.cacheFilePath and util.fileExists(ready.cacheFilePath) then
                finish_wait(function() show(ready) end)
            else
                finish_wait(function() on_error("后台预读已中止，请重试") end)
            end
        end)
        local just_cached = Backend:getCacheChapterFilePath(chapter)
        if just_cached and just_cached.cacheFilePath and util.fileExists(just_cached.cacheFilePath) then
            finish_wait(function() show(just_cached) end)
        end
        return
    end

    local bulk_key = string.format("bulk_chapter:%s:%s", tostring(chapter.book_cache_id), tostring(chapter.chapters_index))
    local bulk_task = TaskQueue.find(bulk_key)
    if bulk_task then
        local bulk_ch = TaskQueue.getChannel(bulk_task.channel)
        if bulk_ch and bulk_ch.paused then
            return on_error("缓存已暂停，可在后台任务中恢复")
        end
        TaskQueue.prioritize(bulk_task)
        local detached = false
        local spinner = TaskProg.showSpinner("正在等待后台缓存", {
            dismissable = true,
            dismiss_callback = function() detached = true end,
        })
        local function finish_wait(fn)
            if detached then return end
            detached = true
            if spinner then spinner:close(); spinner = nil end
            if SkeletonBook._open_generation == generation and fn then fn() end
        end
        bulk_task:on("done", function(ok, res)
            if detached then return end
            local ready = Backend:getCacheChapterFilePath(chapter)
            if ready and ready.cacheFilePath and util.fileExists(ready.cacheFilePath) then
                return finish_wait(function() show(ready) end)
            end
            if ok and H.is_tbl(res) and res.kind == "cbz" then
                if bulk_task._cbz_state ~= "running" then
                    return finish_wait(function() on_error(tostring(bulk_task._cbz_result or "后台缓存失败，请重试")) end)
                end
                if spinner and spinner.setMessage then spinner:setMessage("正在等待漫画打包") end
                bulk_task._cbz_waiters = bulk_task._cbz_waiters or {}
                table.insert(bulk_task._cbz_waiters, function(cbz_ok, cbz_res)
                    if detached then return end
                    local cbz_ready = Backend:getCacheChapterFilePath(chapter)
                    if cbz_ok and cbz_ready and cbz_ready.cacheFilePath and util.fileExists(cbz_ready.cacheFilePath) then
                        finish_wait(function() show(cbz_ready) end)
                    else
                        finish_wait(function() on_error(tostring(cbz_res or "后台缓存失败，请重试")) end)
                    end
                end)
                return
            end
            finish_wait(function() on_error("后台缓存失败，请重试") end)
        end)
        local just_cached = Backend:getCacheChapterFilePath(chapter)
        if just_cached and just_cached.cacheFilePath and util.fileExists(just_cached.cacheFilePath) then
            finish_wait(function() show(just_cached) end)
        end
        return
    end

    return Backend.async:downloadChapter(chapter):loading("正在下载正文 ", function(state, response)
        if state == true then
            Backend:HandleResponse(response, function(data)
                if H.is_tbl(data) and data.cacheFilePath then Backend:onChapterCached(data, nil, bookinfo) end
                if SkeletonBook._open_generation ~= generation then return end
                if H.is_tbl(data) and data.kind == "cbz" then
                    local pending = data
                    local cbz_writer = require("Legado.task.QueueCbz"):new()
                    local total_imgs = #pending.img_sources
                    local progress_bar = (total_imgs > 2) and TaskProg.showBar("正在下载章节图片", { title = "漫画章节下载", max = total_imgs }) or TaskProg.showSpinner("正在下载章节图片")
                    cbz_writer:from_urls_async({
                        output = pending.filePath,
                        images = pending.img_sources,
                        opts = {
                            max_workers = Backend:normalizeDownloadThreads(Backend.settings_data.data.download_threads),
                            comic_info = { name = pending.chapter.title or "" }
                        },
                        on_progress = function(completed)
                            if progress_bar and progress_bar.reportProgress then
                                progress_bar:reportProgress(math.min(completed, total_imgs))
                            end
                        end,
                        on_finish = function(_, result)
                            if progress_bar then progress_bar:close() end
                            if result and result.success then
                                pending.chapter.cacheFilePath = pending.filePath
                                Backend:onChapterCached(pending.chapter, nil, bookinfo)
                                UIManager:nextTick(function()
                                    if SkeletonBook._open_generation == generation then show(pending.chapter) end
                                end)
                            else
                                on_error("章节打包失败")
                            end
                        end,
                    })
                    return
                end

                if not (H.is_tbl(data) and H.is_str(data.cacheFilePath)) then
                    return on_error("下载失败")
                end

                return show(data)
            end, function(err_msg)
                if SkeletonBook._open_generation ~= generation then return end
                on_error(err_msg or "下载章节失败")
            end)
        else
            if SkeletonBook._open_generation ~= generation then return end
            on_error(tostring(response or "下载正文失败"))
        end
    end)
end

function ReadingFlow:refreshCurrentChapter(options)
    options = options or {}
    local on_success = options.on_success or function() MessageBox:notice("本章刷新成功") end
    local on_error = options.on_error or function(err_msg) MessageBox:error("刷新失败: " .. tostring(err_msg)) end

    local reading_chapter = PlgState:readingChapter()

    local is_skeleton = PlgState:isFullBookMode()
    local reader_ui = is_skeleton and ReaderUI and ReaderUI.instance
    local reader_doc = reader_ui and reader_ui.document

    if reader_doc then
        local book_cache_id = reading_chapter and reading_chapter.book_cache_id
        if not book_cache_id and reader_doc.file then
            local ds = DocSettings:open(reader_doc.file)
            book_cache_id = ds and ds:readSetting("book_cache_id")
        end
        if book_cache_id then
            local resolved = Reader:resolveChapter(reader_ui, book_cache_id)
            if resolved then
                reading_chapter = resolved
                PlgState:readingChapter(resolved)
            end
        end
    end

    if not (H.is_tbl(reading_chapter) and reading_chapter.book_cache_id and reading_chapter.chapters_index) then
        return on_error("未获取到当前章节信息")
    end

    if not NetworkMgr:isConnected() then
        return on_error("操作失败, 请检查网络")
    end

    local book_cache_id = reading_chapter.book_cache_id
    local ch_idx = reading_chapter.chapters_index
    local bookinfo = Backend:getBookInfoCache(book_cache_id)

    Backend:clearChapterCache(book_cache_id, ch_idx)
    reading_chapter.isDownLoaded = false
    reading_chapter.cacheFilePath = nil
    if bookinfo then
        reading_chapter.name = bookinfo.name or reading_chapter.name
        reading_chapter.bookUrl = bookinfo.bookUrl or reading_chapter.bookUrl
        reading_chapter.origin = bookinfo.origin or reading_chapter.origin
        reading_chapter.author = bookinfo.author or reading_chapter.author
    end

    return Backend.async:refreshAndDownloadChapter(reading_chapter):loading("正在重新下载本章 ", function(state, response)
        if state == true then
            Backend:HandleResponse(response, function(data)
                if not (H.is_tbl(data) and H.is_str(data.cacheFilePath)) then
                    return on_error("下载章节正文为空")
                end

                Backend:onChapterCached(data, nil, bookinfo)
                if is_skeleton and bookinfo then
                    local raw = util.readFromFile(data.cacheFilePath)
                    if not raw or raw == "" then
                        return on_error("下载章节正文为空")
                    end
                    local synced, sync_err, changed = Store:syncChapter(book_cache_id, ch_idx, raw, bookinfo.name)
                    if not synced then return on_error(sync_err or "EPUB 注入失败") end

                    if reader_doc then
                        local current_ui = ReaderUI and ReaderUI.instance
                        local current = PlgState:readingChapter()
                        if current_ui ~= reader_ui or current_ui.document ~= reader_doc
                                or not current or current.book_cache_id ~= book_cache_id
                                or not PlgState:isFullBookMode() then
                            return
                        end
                        local revision = (Store._epub_revision and Store._epub_revision[reader_doc.file]) or 0
                        if changed ~= false or reader_doc._legado_epub_revision ~= revision then
                            local refreshed, refresh_err = Reader:refreshInPlace(current_ui)
                            if not refreshed then return on_error(refresh_err or "阅读器重载失败") end
                        end
                    end
                    on_success()
                else
                    local LibraryView = require("Legado/LibraryView")
                    local library_obj = LibraryView:getInstance()
                    if library_obj then
                        library_obj:showReaderUI(data)
                    end
                    on_success()
                end
            end, function(err_msg)
                on_error(err_msg)
            end)
        else
            on_error(response or "下载正文失败")
        end
    end, { reentrancy = "replace" })
end

return ReadingFlow
