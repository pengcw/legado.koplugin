local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local Backend = require("Legado/Backend")
local Env = require("Legado.Helper.Env")
local FS = require("Legado.Helper.FS")
local H = require("Legado/Helper")
local MessageBox = require("Legado/MessageBox")
local TaskProg = require("Legado.task.Progress")
local TaskQueue = require("Legado.task.v2")

local CACHE_DIRECTORY_SUFFIX = ".sdr"
local SCAN_REUSE_SECONDS = 60
local recent_scan

local SORT_MODES = {
    { id = "size", label = "占用大小", subtitle = "按大小" },
    { id = "name", label = "书名", subtitle = "按书名" },
    { id = "chapters", label = "缓存章数", subtitle = "按章数" },
}

local function sortSubtitle(mode)
    for _, opt in ipairs(SORT_MODES) do
        if opt.id == mode then return opt.subtitle end
    end
    return "按大小"
end

local function formatCacheProgress(summary, compact)
    local cached = summary.cached_count or 0
    local total = summary.total_count or 0
    if total > 0 then
        return compact
            and string.format("%d/%d", cached, total)
            or string.format("%d / %d 章", cached, total)
    end
    return compact and tostring(cached) or string.format("%d 章", cached)
end

local function fileAttributes(path)
    local fn = lfs.symlinkattributes
    local ok, attr = pcall(fn, path)
    return ok and attr or nil
end

local function isChapterPayload(entry, attr, is_root)
    if not is_root or not attr or attr.mode ~= "file"
            or (tonumber(attr.size) or 0) <= 0 then
        return false
    end
    if entry:match("^cover%.") then return false end

    local extension = entry:match("%.([^%.]+)$")
    if not extension then return false end
    local ext_map = Env.CHAPTER_CACHE_EXTENSIONS
    if ext_map then
        return ext_map[extension] == true or ext_map[extension:lower()] == true
    end
    return false
end

local function scanCacheDirectories(root, temp, confirmed)
    local summaries = {}
    local cutoff = temp and os.time() - 24 * 60 * 60

    local function scanDirectory(path, is_root)
        local size, chapter_count = 0, 0
        local ok, iterator, state = pcall(lfs.dir, path)
        if not ok or not iterator then return size, chapter_count end

        pcall(function()
            for entry in iterator, state do
                if entry ~= "." and entry ~= ".." then
                    local child = FS.joinPath(path, entry)
                    local attr = fileAttributes(child)
                    if attr and attr.mode == "file" then
                        size = size + (tonumber(attr.size) or 0)
                        if temp and (entry:match("^.+%.tmp%-%w%w%w%w%w%w$") or
                                (is_root and (entry == "cover.downloading" or entry:match("^.+%.cbz%.downloading$")
                                    or entry:match("^%.legado%-write%-%w%w%w%w%w%w$")))) then
                            temp.count = temp.count + 1
                            if attr.modification and attr.modification < cutoff then
                                if not confirmed then
                                    temp.paths[child] = true
                                    temp.bytes = temp.bytes + attr.size
                                    temp.stale = temp.stale + 1
                                elseif confirmed[child] then
                                    if os.remove(child) then temp.removed = temp.removed + 1
                                    else temp.failed = temp.failed + 1 end
                                end
                            end
                        end
                        if isChapterPayload(entry, attr, is_root) then
                            chapter_count = chapter_count + 1
                        end
                    elseif attr and attr.mode == "directory" then
                        size = size + scanDirectory(child, false)
                    end
                end
            end
        end)
        return size, chapter_count
    end

    local ok, iterator, state = pcall(lfs.dir, root)
    if not ok or not iterator then return summaries end
    pcall(function()
        for entry in iterator, state do
            if entry ~= "." and entry ~= ".."
                    and entry:sub(-#CACHE_DIRECTORY_SUFFIX) == CACHE_DIRECTORY_SUFFIX then
                local cache_id = entry:sub(1, -#CACHE_DIRECTORY_SUFFIX - 1)
                local path = FS.joinPath(root, entry)
                local attr = fileAttributes(path)
                if cache_id ~= "" and attr and attr.mode == "directory" then
                    local size, chapter_count = scanDirectory(path, true)
                    if chapter_count > 0 then
                        table.insert(summaries, {
                            cache_id = cache_id,
                            size = size,
                            cached_count = chapter_count,
                        })
                    end
                end
            end
        end
    end)
    return summaries
end

local M = Menu:extend{
    name = "cache_manager",
    title = "书籍缓存",
    subtitle = "正在统计缓存",
    _sort_mode = "size",
    align_baselines = true,
    is_borderless = true,
    covers_fullscreen = true,
    single_line = false,
    _scan_token = 0,
    _scan_task = nil,
    _scan_progress = nil,
    title_bar_fm_style = true,
}

function M:init()
    Menu.init(self)
    require("Legado.Helper.TitleBarActions").apply(self, {
        { id = "sort", svg = "sort.svg", icon = "appbar.menu", callback = function() self:openSortDialog() end },
        { id = "clear", svg = "trash.svg", icon = "appbar.menu", callback = function() self:openBatchCleanDialog() end },
        { id = "refresh", icon = "cre.render.reload", callback = function() self:forceRefresh() end },
    })
    local DPadFocus = require("Legado.Helper.DPadFocus")
    DPadFocus.bindMenuToggle(self)
    DPadFocus.bindRightHoldOrMove(self, Menu.onRight)
    DPadFocus.bindKeyboard(self, "OpenSort", { { "s" } }, function(c) c:openSortDialog() end)
    DPadFocus.bindKeyboard(self, "ForceRefresh", { { "F5" } }, function(c) c:forceRefresh() end)
    self:refreshItems(true)
end

function M:generateEmptyViewItemTable()
    return {{
        text = self._scan_message or "暂无书籍缓存",
        dim = true,
        select_enabled = false,
    }}
end

function M:generateItemTable(summaries)
    local items = {}
    for _, summary in ipairs(summaries) do
        local text
        if summary.name and summary.name ~= "" then
            text = (summary.author and summary.author ~= "")
                and string.format("%s (%s)", summary.name, summary.author)
                or summary.name
        else
            text = string.format("[未关联] %s", summary.cache_id)
        end
        table.insert(items, {
            cache_id = summary.cache_id,
            summary = summary,
            text = text,
            mandatory = string.format("%s · %s",
                FS.formatFileSize(summary.size or 0),
                formatCacheProgress(summary, true)),
        })
    end
    return items
end

function M:_cancelScan()
    self._scan_token = self._scan_token + 1
    if self._scan_task then
        pcall(self._scan_task.cancel, self._scan_task, "scan_cancelled")
        self._scan_task = nil
    end
end

function M:_closeScanProgress()
    if self._scan_progress then
        self._scan_progress:close()
        self._scan_progress = nil
    end
end

function M:_updateItems(summaries, no_recalculate_dimen)
    self._summaries = summaries
    table.sort(summaries, function(a, b)
        if self._sort_mode == "size" and a.size ~= b.size then
            return a.size > b.size
        elseif self._sort_mode == "chapters" then
            local ac, bc = a.cached_count or 0, b.cached_count or 0
            if ac ~= bc then return ac > bc end
            if a.size ~= b.size then return a.size > b.size end
        end
        local a_name, b_name = a.name or a.cache_id, b.name or b.cache_id
        if a_name ~= b_name then return a_name < b_name end
        return a.cache_id < b.cache_id
    end)
    if #summaries > 0 then
        self.item_table = self:generateItemTable(summaries)
        self.multilines_show_more_text = false
        self.items_per_page = nil
    else
        self.item_table = self:generateEmptyViewItemTable()
        self.multilines_show_more_text = true
        self.items_per_page = 1
    end
    local bytes = 0
    for _, summary in ipairs(summaries) do bytes = bytes + (summary.size or 0) end
    self.subtitle = self._scan_message or string.format("%d 项 · 共 %s · %s", #summaries,
        FS.formatFileSize(bytes), sortSubtitle(self._sort_mode))
    if self.title_bar then self.title_bar:setSubTitle(self.subtitle, true) end
    self:updateItems(nil, no_recalculate_dimen)
end

function M:_enrichSummaries(scanned)
    local summaries = {}
    local cached_info = Backend.dbManager:getAllBookCacheInfo()
    for _, disk in ipairs(scanned or {}) do
        local info = cached_info[disk.cache_id] or {}
        table.insert(summaries, {
            cache_id = disk.cache_id,
            bookinfo = info.book_self_id and info or nil,
            name = info.name,
            author = info.author,
            cached_count = disk.cached_count or 0,
            total_count = info.total_count or 0,
            size = disk.size or 0,
        })
    end
    return summaries
end

function M:refreshItems(no_recalculate_dimen, force_refresh, report_temp)
    self:_cancelScan()
    self:_closeScanProgress()
    local token = self._scan_token
    local cache_root = Env.getTempDirectory()
    self._scan_message = nil
    if force_refresh then recent_scan = nil end
    if recent_scan and recent_scan.root == cache_root then
        local elapsed = os.time() - recent_scan.updated_at
        if elapsed >= 0 and elapsed < SCAN_REUSE_SECONDS then
            self:_updateItems(self:_enrichSummaries(recent_scan.scanned), no_recalculate_dimen)
            return
        end
    end

    self._scan_message = "正在统计缓存"
    self:_updateItems(self._summaries or {}, no_recalculate_dimen)

    self._scan_progress = TaskProg.showSpinner("正在统计缓存")
    local scan_task = TaskQueue.spawn(function()
        local temp = report_temp and {count = 0, stale = 0, bytes = 0, paths = {}} or nil
        local books = scanCacheDirectories(cache_root, temp)
        return {books = books, temp = temp}
    end, { result_codec = "buffer" })
    self._scan_task = scan_task
    scan_task:on("done", function(ok, scanned)
        if token ~= self._scan_token then return end
        self._scan_task = nil
        self:_closeScanProgress()
        if not ok or not H.is_tbl(scanned) then
            self._scan_message = "统计失败，请点刷新重试"
            self:_updateItems(self._summaries or {}, true)
            MessageBox:error("缓存扫描失败，请稍后重试")
            return
        end

        self._scan_message = nil
        local summaries = self:_enrichSummaries(scanned.books)
        recent_scan = {root = cache_root, updated_at = os.time(), scanned = scanned.books}
        self:_updateItems(summaries, no_recalculate_dimen)
        if report_temp then
            local temp = scanned.temp
            if temp.stale == 0 then
                MessageBox:notice("没有可清理的临时文件。")
                return
            end
            MessageBox:confirm(string.format("清理 %d 个临时文件（%s）？",
                temp.stale, FS.formatFileSize(temp.bytes)), function(yes)
                if not yes then return end
                TaskProg.loading("正在清理临时文件", function()
                    local result = {count = 0, removed = 0, failed = 0}
                    scanCacheDirectories(cache_root, result, temp.paths)
                    return result
                end, function(ok_clean, result)
                    if not ok_clean then MessageBox:error("临时文件清理失败，请重试。")
                    else
                        MessageBox:notice(string.format("已清理 %d 个临时文件。", result.removed)
                            .. (result.failed > 0 and string.format("%d 个删除失败。", result.failed) or ""))
                    end
                    self:forceRefresh()
                end)
            end, {ok_text = "清理"})
        end
    end)
end

function M:forceRefresh()
    self:refreshItems(true, true)
end

function M:setSortMode(mode)
    self._sort_mode = mode
    self.page, self.itemnumber = 1, nil
    self:_updateItems(self._summaries or {}, true)
end

function M:openSortDialog()
    local dialog
    local function select(mode)
        UIManager:close(dialog)
        self:setSortMode(mode)
    end
    local buttons = {}
    for _, opt in ipairs(SORT_MODES) do
        local prefix = self._sort_mode == opt.id and "✓ " or ""
        table.insert(buttons, {{
            text = prefix .. opt.label,
            callback = function() select(opt.id) end,
        }})
    end
    dialog = require("ui/widget/buttondialog"):new{
        title = "排序方式",
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:openBatchCleanDialog()
    local orphans, orphan_bytes = {}, 0
    for _, summary in ipairs(self._summaries or {}) do
        if not summary.bookinfo then
            table.insert(orphans, summary)
            orphan_bytes = orphan_bytes + (summary.size or 0)
        end
    end
    local dialog
    local buttons = {{ {
        text = "扫描临时文件",
        callback = function()
            UIManager:close(dialog)
            self:refreshItems(true, true, true)
        end,
    } }}
    if #orphans > 0 then
        table.insert(buttons, {{
            text = string.format("清理未关联缓存（%d 项 · %s）", #orphans, FS.formatFileSize(orphan_bytes)),
            callback = function()
                UIManager:close(dialog)
                self:confirmCleanOrphans(orphans, orphan_bytes)
            end,
        }})
    end
    table.insert(buttons, {{
        text = "清空全部缓存与记录",
        callback = function()
            UIManager:close(dialog)
            self:confirmClearAll(function() self:forceRefresh() end)
        end,
    }})
    table.insert(buttons, {{
        text = "取消",
        callback = function() UIManager:close(dialog) end,
    }})
    dialog = require("ui/widget/buttondialog"):new{
        title = "批量清理",
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:confirmCleanOrphans(orphans, orphan_bytes)
    if not orphans or #orphans == 0 then return end
    MessageBox:confirm(string.format(
        "请确认清除 %d 项未关联缓存（共 %s）？\n（不影响当前书架书籍的缓存）",
        #orphans, FS.formatFileSize(orphan_bytes or 0)
    ), function(result)
        if not result then return end
        Backend:closeDbManager()
        TaskProg.loading("清理中 ", function()
            local failed = 0
            for _, summary in ipairs(orphans) do
                local resp = Backend:purgeBookCache(summary.cache_id)
                if not H.is_tbl(resp) or resp.isSuccess == false then
                    failed = failed + 1
                end
            end
            return { isSuccess = failed == 0, failed = failed }
        end, function(state, response)
            if state ~= true then
                MessageBox:error("清理失败：", tostring(response))
                return
            end
            if H.is_tbl(response) and (response.failed or 0) > 0 then
                MessageBox:notice(string.format("已清理，%d 项失败", response.failed))
            else
                MessageBox:success("已清理未关联缓存")
            end
            self:forceRefresh()
        end)
    end, {
        title = "清理未关联缓存",
        ok_text = "清理",
        cancel_text = "取消",
    })
end

function M:showBookActions(item)
    if not item or not item.cache_id then return end
    local summary = item.summary or {}
    local bookinfo = Backend:getBookInfoCache(item.cache_id)
    local associated = H.is_tbl(bookinfo) and bookinfo.cache_id == item.cache_id
    if not associated then bookinfo = summary.bookinfo or summary end
    local dialog
    local buttons = {}

    if associated then
        table.insert(buttons, {{
            text = "缓存全书",
            callback = function()
                UIManager:close(dialog)
                require("Legado/ExportDialog"):new{bookinfo = bookinfo}:cacheAllChapters(function()
                    self:forceRefresh()
                end)
            end,
        }})
        table.insert(buttons, {{
            text = "导出书籍",
            callback = function()
                UIManager:close(dialog)
                require("Legado/ExportDialog"):new{bookinfo = bookinfo}:exportBook()
            end,
        }})
    elseif summary.bookinfo then
        table.insert(buttons, {{
            text = "离线导出",
            callback = function()
                UIManager:close(dialog)
                require("Legado/ExportDialog"):new{bookinfo = bookinfo}:exportBook(true)
            end,
        }})
    end

    table.insert(buttons, {{
        text = "清理缓存",
        callback = function()
            UIManager:close(dialog)
            self:confirmClean(bookinfo, summary)
        end,
    }})
    table.insert(buttons, {{
        text = "取消",
        callback = function() UIManager:close(dialog) end,
    }})

    dialog = require("ui/widget/buttondialog"):new{
        title = string.format("《%s》 (%s)\n\n已缓存：%s\n缓存占用：%s",
            bookinfo.name or "未关联缓存",
            bookinfo.author or item.cache_id,
            formatCacheProgress(summary), FS.formatFileSize(summary.size or 0)),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:confirmClean(bookinfo, summary)
    local cache_id = summary.cache_id or bookinfo.cache_id
    MessageBox:confirm(string.format(
        "请确认清除《%s》的章节缓存：\n\n已缓存：%s\n缓存占用：%s",
        bookinfo.name or "未关联缓存",
        formatCacheProgress(summary),
        FS.formatFileSize(summary.size or 0)
    ), function(result)
        if not result then return end
        Backend:closeDbManager()
        TaskProg.loading("清理中 ", function()
            return Backend:purgeBookCache(cache_id)
        end, function(state, response)
            if state ~= true then
                MessageBox:error("清理失败：", tostring(response))
                return
            end
            Backend:HandleResponse(response, function()
                MessageBox:success("已清理")
                self:forceRefresh()
            end, function(err_msg)
                MessageBox:error("请稍后重试：", err_msg)
            end)
        end)
    end, {
        title = string.format("《%s》 (%s)",
            bookinfo.name or "未关联缓存",
            bookinfo.author or cache_id),
        ok_text = "清理",
        cancel_text = "取消",
    })
end

function M:confirmClearAll(on_done)
    MessageBox:confirm(
        "是否清空本地书架所有已缓存章节与阅读记录？\n（刷新会重新下载）",
        function(result)
            if not result then return end
            Backend:closeDbManager()
            TaskProg.loading("清除中", function()
                return Backend:cleanAllBookCaches()
            end, function(state, response)
                if state ~= true then return end
                Backend:HandleResponse(response, function()
                    local settings = Backend:getSettings()
                    settings.servers_history = {}
                    Backend:saveSettings(settings)
                    MessageBox:notice("已清除")
                    recent_scan = nil
                    if H.is_func(on_done) then on_done() end
                end, function(err_msg)
                    MessageBox:error("操作失败：", tostring(err_msg))
                end)
            end)
        end, { ok_text = "清空", cancel_text = "取消" })
end

function M:onMenuChoice(item)
    if item and item.select_enabled ~= false then
        self:showBookActions(item)
    end
    return true
end

function M:onMenuHold(item)
    if item and item.select_enabled ~= false and item.cache_id then
        local summary = item.summary or {}
        local bookinfo = Backend:getBookInfoCache(item.cache_id)
        if not (H.is_tbl(bookinfo) and bookinfo.cache_id == item.cache_id) then
            bookinfo = summary.bookinfo or summary
        end
        self:confirmClean(bookinfo, summary)
    end
    return true
end

function M:onCloseWidget()
    self:_cancelScan()
    self:_closeScanProgress()
    Menu.onCloseWidget(self)
end

function M:open()
    local manager = M:new{}
    UIManager:show(manager)
    return manager
end

return M
