local Backend = require("Legado/Backend")
local logger = require("logger")
local util = require("util")
local H = require("Legado/Helper")
local Env = require("Legado.Helper.Env")
local FS = require("Legado.Helper.FS")
local Probe = require("Legado.Helper.Probe")
local DocSettings = require("docsettings")
local M = { _epub_revision = {} }

local function ensure_directory(dir)
    if not (H.is_str(dir) and dir ~= "") then return nil, "整本缓存保存目录无效" end
    if util.directoryExists(dir) then return dir end
    pcall(FS.checkAndCreateFolder, dir)
    if util.directoryExists(dir) then return dir end
    return nil, "整本缓存保存目录不可用，且无法创建：" .. dir
end

function M:getPath(book_cache_id, book_name)
    if not book_cache_id then return nil end
    local recorded, unavailable = self:location(book_cache_id)
    if recorded or unavailable then return recorded end
    local output_dir = Env.getFullBookCacheOutputDir(Backend:getSettings())
    if not (H.is_str(output_dir) and output_dir ~= "") then return nil end
    return Env.getVirtualBookEpubPath(book_cache_id, book_name, output_dir)
end

local function save_location(record, key, value)
    FS.checkAndCreateFolder(util.splitFilePathName(record.file))
    record:saveSetting(key, value):flush()
end

function M:location(book_cache_id, epub_path)
    if not (H.is_str(book_cache_id) and book_cache_id ~= "") then return nil end
    local record = Backend:getLuaConfig(self:getLocationRecord(book_cache_id))
    local old = record:readSetting("path")
    if H.is_str(old) and old ~= "" then
        if require("libs/libkoreader-lfs").attributes(old, "mode") == "file" and util.fileExists(old) then return old end
        return nil, old
    end
    if epub_path and util.fileExists(epub_path) then
        save_location(record, "path", epub_path)
        return epub_path
    end
end

function M:relocateEpub(id, path)
    local metadata = require("Legado.Skeleton.Epub").readSkeletonMetadata(path)
    if not metadata or metadata.book_cache_id ~= id then return nil, "骨架 EPUB 身份不匹配" end
    save_location(Backend:getLuaConfig(self:getLocationRecord(id)), "path", path)
    return path
end

function M:htmlPaths(id, path, previous)
    local record = Backend:getLuaConfig(self:getLocationRecord(id))
    local paths = record:readSetting("html_paths") or {}
    if path then
        local changed = false
        if previous and previous ~= path then
            for i, item in ipairs(paths) do
                if item == previous then table.remove(paths, i); changed = true; break end
            end
        end
        if not util.arrayContains(paths, path) then
            paths[#paths + 1] = path
            changed = true
        end
        if changed then save_location(record, "html_paths", paths) end
    end
    return paths
end

function M:getLocationRecord(book_cache_id)
    return FS.joinPath(Env.getTempDirectory(), book_cache_id .. ".sdr/virtual_book_location.lua")
end

function M:isSupported()
    return require("Legado.Skeleton.Epub").isSupported()
end

function M:isPlaceholder(content)
    return require("Legado.Skeleton.Epub").isPlaceholderHtml(content)
end

function M:isUsable(path, book_cache_id)
    if not (H.is_str(path) and util.fileExists(path)) then return false end

    local ds = DocSettings:open(path)
    if not ds or ds:readSetting("book_cache_id") ~= book_cache_id then return false end

    local SkeletonEpub = require("Legado.Skeleton.Epub")
    local version = ds:readSetting("virtual_book_schema_version") or 0
    local chapters_count = ds:readSetting("virtual_book_chapters_count") or 0
    return version >= SkeletonEpub.SKELETON_SCHEMA_VERSION and chapters_count > 0
end

local function cached_chapter_content(chapter)
    local cached = Backend:getCacheChapterFilePath(chapter, true)
    local path = (cached and cached.cacheFilePath) or chapter.cacheFilePath
    if path and util.fileExists(path) and not path:lower():match("%.cbz$") then
        local data = util.readFromFile(path)
        if data and data ~= "" and not M:isPlaceholder(data) then return data end
    end
end

function M:hasCachedChapter(book_cache_id)
    for _, chapter in ipairs(Backend:getReadableChapters(book_cache_id) or {}) do
        if cached_chapter_content(chapter) then return true end
    end
    return false
end

function M:ensureEpub(bookinfo, _, custom_output_path, rebuild)
    if not (H.is_tbl(bookinfo) and bookinfo.cache_id) then
        return nil, "invalid bookinfo"
    end
    local book_cache_id = bookinfo.cache_id
    local recorded, unavailable = self:location(book_cache_id)
    if unavailable then return nil, "已登记的骨架 EPUB 不可用：" .. unavailable end
    if recorded then custom_output_path = recorded end
    local output_dir, dir_err
    if custom_output_path then
        output_dir = util.splitFilePathName(custom_output_path)
        output_dir, dir_err = ensure_directory(output_dir)
    else
        output_dir, dir_err = Backend:ensureFullBookCacheOutputDir()
    end
    if not output_dir then return nil, dir_err end

    local epub_path = custom_output_path or Env.getVirtualBookEpubPath(
        book_cache_id,
        string.format("%s-%s", bookinfo.name or bookinfo.title or "未知书名", bookinfo.author or "未知作者"),
        output_dir
    )
    if not epub_path then return nil, "cannot resolve epub path" end

    local SkeletonEpub = require("Legado.Skeleton.Epub")
    local SKELETON_SCHEMA_VERSION = SkeletonEpub.SKELETON_SCHEMA_VERSION or 3
    if util.fileExists(epub_path) then
        local metadata = SkeletonEpub.readSkeletonMetadata(epub_path)
        if not metadata or metadata.book_cache_id ~= book_cache_id then return nil, "目标文件不是本书骨架 EPUB" end
    end
    if not rebuild and FS.getFileSize(epub_path) > 1024 then
        local ds = DocSettings:open(epub_path)
        local ver = ds and ds:readSetting("virtual_book_schema_version")
        local stored_book_cache_id = ds and ds:readSetting("book_cache_id")
        local stored_chapters_count = ds and ds:readSetting("virtual_book_chapters_count")
        if not ver or stored_book_cache_id ~= book_cache_id or not H.is_num(stored_chapters_count) or stored_chapters_count < 1 then
            local preserve_ver = ver and stored_book_cache_id == book_cache_id
            local restored, metadata = SkeletonEpub.restoreDocSettings(epub_path, book_cache_id)
            ver = restored and (metadata.schema_version or preserve_ver) or nil
        end
        if ver and ver >= SKELETON_SCHEMA_VERSION then
            self:location(book_cache_id, epub_path)
            return epub_path
        end
    end

    local chapters = Backend:getReadableChapters(book_cache_id)
    if not H.is_tbl(chapters) or #chapters == 0 then
        return nil, "目录为空或获取失败，请先刷新书籍目录"
    end

    local cover_path = bookinfo.cover_path or Backend:get_default_cover_cache(book_cache_id)
    if not cover_path then
        local ImageUtil = require("Legado.Helper.ImageUtil")
        cover_path = ImageUtil.get_default_cover_cache(book_cache_id)
    end

    local toc = {}
    local chapters_content = {}
    for i, ch in ipairs(chapters) do
        local ch_idx = ch.chapters_index or (i - 1)
        table.insert(toc, {
            index = ch_idx,
            title = ch.title or ch.name or string.format("第%d章", ch_idx + 1),
        })
        chapters_content[ch_idx] = cached_chapter_content(ch)
    end
    if next(chapters_content) == nil then
        return nil, "至少缓存一章正文后才能创建骨架书籍"
    end

    local ok_build, err_build = SkeletonEpub.buildSkeleton({
        bookinfo = {
            title = bookinfo.name or bookinfo.title or "未知书名",
            author = bookinfo.author or "未知作者",
            description = bookinfo.intro or "",
            cache_id = book_cache_id,
        },
        toc = toc,
        chapters_content = chapters_content,
        cover_path = cover_path,
        output_path = epub_path,
    })

    if not ok_build then return nil, err_build end
    self:location(book_cache_id, epub_path)
    return epub_path
end

function M:syncNewChapters(book_cache_id, book_name, on_appended)
    if not book_cache_id then return false end
    local bookinfo = Backend:getBookInfoCache(book_cache_id)
    local full_name = (bookinfo and bookinfo.name) and string.format("%s-%s", bookinfo.name, bookinfo.author or "未知作者") or book_name
    local epub_path = self:getPath(book_cache_id, full_name)
    if not (epub_path and util.fileExists(epub_path)) then return false end

    local chapters = Backend:getReadableChapters(book_cache_id)
    if not (H.is_tbl(chapters) and #chapters > 0) then return false end

    local ds = DocSettings:open(epub_path)
    local epub_ch_count = ds and ds:readSetting("virtual_book_chapters_count")
    if not epub_ch_count then
        epub_ch_count = #chapters
        if ds then ds:saveSetting("virtual_book_chapters_count", epub_ch_count):flush() end
        return false
    end

    if #chapters > epub_ch_count then
        local SkeletonEpub = require("Legado.Skeleton.Epub")
        local new_toc = {}
        local new_contents = {}
        for i = epub_ch_count + 1, #chapters do
            local ch = chapters[i]
            local ch_idx = ch.chapters_index or (i - 1)
            table.insert(new_toc, {
                index = ch_idx,
                title = ch.title or ch.name or string.format("第%d章", ch_idx + 1),
            })
            local ch_cache = Backend:getCacheChapterFilePath(ch, true)
            local cache_file = (ch_cache and ch_cache.cacheFilePath) or ch.cacheFilePath
            if cache_file and util.fileExists(cache_file) and not cache_file:lower():match("%.cbz$") then
                local data = util.readFromFile(cache_file)
                if data and data ~= "" and not SkeletonEpub.isPlaceholderHtml(data) then
                    new_contents[ch_idx] = data
                end
            end
        end

        if #new_toc > 0 then
            local ok, err = SkeletonEpub.appendChapters(epub_path, new_toc, new_contents, book_cache_id)
            if ok then
                self._epub_revision = self._epub_revision or {}
                self._epub_revision[epub_path] = (self._epub_revision[epub_path] or 0) + 1
                if ds then ds:saveSetting("virtual_book_chapters_count", #chapters):flush() end
                if on_appended then on_appended(epub_path) end
                return true
            else
                logger.warn("syncVirtualBookNewChapters append failed: " .. tostring(err))
            end
        end
    end
    return false
end

function M:syncChapters(book_cache_id, chapters_map, book_name)
    if not book_cache_id or not chapters_map or next(chapters_map) == nil then return false end
    local bookinfo = Backend:getBookInfoCache(book_cache_id)
    local full_name = (bookinfo and bookinfo.name) and string.format("%s-%s", bookinfo.name, bookinfo.author or "未知作者") or book_name
    local epub_path = self:getPath(book_cache_id, full_name)
    if not epub_path or not util.fileExists(epub_path) then return false end

    local count = 0
    for _ in pairs(chapters_map) do count = count + 1 end

    local title_toc = {}
    for ch_idx in pairs(chapters_map) do
        if H.is_num(ch_idx) then
            local chapter = Backend:getChapterInfoCache(book_cache_id, ch_idx)
            if H.is_tbl(chapter) then
                title_toc[ch_idx + 1] = { title = chapter.title }
            end
        end
    end

    local t_inject_start = Probe.start("Inject", "批量注入", string.format("共%d章 (book_id: %s)", count, tostring(book_cache_id)))
    local SkeletonEpub = require("Legado.Skeleton.Epub")
    local ok, err, changed = SkeletonEpub.updateChapters(epub_path, chapters_map, {
        toc = title_toc,
        get_toc = function()
            return Backend:getReadableChapters(book_cache_id)
        end,
    }, book_cache_id)

    if not ok and H.is_tbl(bookinfo)
            and tostring(err):find("^skeleton_structure_mismatch:") then
        logger.warn("virtual book structure mismatch, rebuilding:", tostring(err))
        local rebuilt_path, rebuild_err = self:ensureEpub(bookinfo, nil, epub_path, true)
        if rebuilt_path and util.fileExists(rebuilt_path) then
            ok, err, changed = SkeletonEpub.updateChapters(rebuilt_path, chapters_map, {
                toc = title_toc,
                get_toc = function()
                    return Backend:getReadableChapters(book_cache_id)
                end,
            }, book_cache_id)
            if ok then changed = true end
        else
            err = "rebuild skeleton failed: " .. tostring(rebuild_err or err)
        end
    end

    if ok then
        if changed ~= false then
            self._epub_revision = self._epub_revision or {}
            self._epub_revision[epub_path] = (self._epub_revision[epub_path] or 0) + 1
        end
        Probe.done("Inject", "批量注入完成", string.format("共%d章 (book_id: %s)", count, tostring(book_cache_id)), t_inject_start, "200 OK")
    else
        Probe.fail("Inject", "批量注入失败", string.format("共%d章 (book_id: %s)", count, tostring(book_cache_id)), t_inject_start, tostring(err))
    end
    return ok, err, changed
end

function M:syncChapter(book_cache_id, chapter_idx, raw_content, book_name)
    return self:syncChapters(book_cache_id, { [chapter_idx] = raw_content }, book_name)
end

function M:createTransformHook(book_cache_id)
    local SkeletonEpub = require("Legado.Skeleton.Epub")
    return {
        transformEntry = function(_, path)
            local ch_idx = SkeletonEpub.parseChapterIndexFromEntryPath(path)
            if ch_idx and Backend.dbManager then
                local ch = Backend.dbManager:findChapterByIndex(book_cache_id, ch_idx)
                local ch_cache = ch and Backend:getCacheChapterFilePath(ch, true)
                local cache_file = (ch_cache and ch_cache.cacheFilePath) or (ch and ch.cacheFilePath)
                if cache_file and util.fileExists(cache_file) and not cache_file:lower():match("%.cbz$") then
                    local raw = util.readFromFile(cache_file)
                    if raw and raw ~= "" and not SkeletonEpub.isPlaceholderHtml(raw) then
                        return SkeletonEpub.formatChapterXhtml(ch_idx, ch.title or ch.name, raw)
                    end
                end
            end
            return nil
        end
    }
end

return M
