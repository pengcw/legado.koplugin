local logger = require("logger")
local util = require("util")
local TaskQueue = require("Legado.task.v2")
local ZipUtil = require("Legado.Helper.ZipUtil")
local ZipWrite = ZipUtil.Writer
local ImageUtil = require("Legado.Helper.ImageUtil")
local image_meta = require("Legado.Helper.image_meta")
local H = require("Legado/Helper")
local FS = require("Legado.Helper.FS")
local Probe = require("Legado.Helper.Probe")

local M = {}
M.__index = M

local function apply_params(obj, params)
    if type(params) == "table" then
        for k, v in pairs(params) do
            obj.params[k] = v
        end
    end
    return obj
end

setmetatable(M, {
    __call = function(cls, initial_params)
        local obj = cls:new()
        if initial_params then
            apply_params(obj, initial_params)
        end
        return obj
    end
})

local function valid_entry_name(name)
    if type(name) ~= "string" or name == "" then return false end
    name = name:gsub("\\", "/")
    if name:sub(1, 1) == "/" then return false end
    if name:match("^%a+:") then return false end
    for part in name:gmatch("[^/]+") do
        if part == ".." then return false end
    end
    return true
end

function M:new()
    local o = setmetatable({}, M)
    o.channel_name = nil
    o.channel = nil
    o.writer = nil
    o.output = nil
    o.images = nil
    o.total = 0
    o.completed = 0
    o.succeeded = 0
    o.failed = 0
    o.aborted = false
    o.finished = false
    o.params = {}
    return o
end

function M:_finalize(is_aborted)
    if self.finished then return end
    self.finished = true
    self.aborted = is_aborted or self.aborted

    local close_ok = true
    if self.writer then
        if type(self.params.finalize_callback) == "function" then
            local entries_ok, entries = pcall(self.params.finalize_callback, {
                aborted = self.aborted,
                total = self.total,
                completed = self.completed,
                succeeded = self.succeeded,
                failed = self.failed,
            })
            if not entries_ok then
                close_ok = false
                logger.err("CBZ finalize_callback failed:", tostring(entries))
            elseif type(entries) == "table" then
                for _, entry in ipairs(entries) do
                    if type(entry) == "table" and entry.name and type(entry.data) == "string" then
                        local call_ok, add_ok, add_err = pcall(self.writer.add, self.writer, entry.name, entry.data, entry.no_compression)
                        if not call_ok then
                            close_ok = false
                            logger.warn("finalize entry add panic:", entry.name, tostring(add_ok))
                            break
                        end
                        if add_ok ~= true then
                            close_ok = false
                            logger.warn("finalize entry add failed:", entry.name, tostring(add_err or add_ok))
                            break
                        end
                    end
                end
            end
        end
        local close_call_ok, close_ret, close_err = pcall(self.writer.close, self.writer)
        if not close_call_ok then
            close_ok = false
            logger.err("CBZ writer close panic:", tostring(close_ret))
        elseif close_ret == false then
            close_ok = false
            logger.err("CBZ writer close failed:", tostring(close_err or "unknown error"))
        end
        self.writer = nil
    end

    local success = not self.aborted and close_ok
        and ((self.params.allow_failed and self.succeeded > 0) or self.succeeded == self.total)
    if not success and not self.params.keep_partial and self.output then
        pcall(os.remove, self.output)
    end

    if self.params.on_finish then
        pcall(self.params.on_finish, self.aborted, {
            output = self.output,
            total = self.total,
            completed = self.completed,
            succeeded = self.succeeded,
            failed = self.failed,
            success = success
        })
    end

    if self.channel then
        local channel_name = self.channel_name
        self.channel = nil
        self.channel_name = nil
        if channel_name then
            pcall(TaskQueue.destroyChannel, channel_name)
        end
    end
end

function M:start(params)
    if params then
        apply_params(self, params)
    end

    if self.channel or self.writer then
        return nil, "CBZ writer is already running"
    end

    self.output = self.params.output
    self.images = self.params.images
    local downimg = self.params.downimg

    if type(self.output) ~= "string" or self.output == "" then return nil, "missing output" end
    if type(self.images) ~= "table" then return nil, "missing images" end
    if type(downimg) ~= "function" then return nil, "missing downimg" end

    for i, item in ipairs(self.images) do
        if type(item) ~= "table" then return nil, "invalid image item at index " .. i end
        if not valid_entry_name(item.name) then return nil, "invalid zip entry name at index " .. i end
    end

    self.total = #self.images
    self.completed = 0
    self.succeeded = 0
    self.failed = 0
    self.aborted = false
    self.finished = false

    local max_workers = math.max(math.floor(tonumber(self.params.max_workers) or 3), 1)
    local max_retries = math.max(math.floor(tonumber(self.params.max_retries) or 2), 0)

    local new_ok, writer = pcall(ZipWrite.new, ZipWrite)
    if not new_ok or not writer then
        return nil, "failed to init zip backend: " .. tostring(writer)
    end
    local open_ok, open_err = writer:open(self.output)
    if not open_ok then
        pcall(writer.close, writer)
        return nil, "failed to open cbz: " .. self.output .. (open_err and (": " .. tostring(open_err)) or "")
    end
    self.writer = writer

    self.channel_name = self.params.channel_name or ("cbz_writer_" .. tostring(self))
    self.channel = TaskQueue.channel(self.channel_name, {
        max_workers = max_workers,
        retry = { max = max_retries, delay = 0.5, backoff = 1.5 },
    })

    if self.params.on_start then pcall(self.params.on_start, self.total) end

    if self.total == 0 then
        self:_finalize(false)
        return true
    end

    local remaining = self.total
    local item_timeout = self.params.timeout or 1200

    local function handle_item_end(index, item, success, result, retries_used)
        local should_abort = false
        if self.aborted then
            should_abort = true
        elseif type(self.params.check_running) == "function" and self.params.check_running() then
            self.aborted = true
            should_abort = true
        else
            self.completed = self.completed + 1
            if not success or (type(result) ~= "string" or #result == 0) then
                self.failed = self.failed + 1
                local err_msg = success and "empty image data" or tostring(result)

                if self.params.on_progress then
                    pcall(self.params.on_progress, self.completed, self.total, index, item, false, err_msg, retries_used)
                end

                if not self.params.allow_failed then
                    logger.warn(string.format("CBZBatchWriter: download failed for [%s]: %s", item.name, err_msg))
                    self.aborted = true
                    should_abort = true
                end
            else
                if item.auto_page then
                    item.name = string.format("%d.%s", item.auto_page, image_meta.sniff_format(result) or "img")
                end
                local add_ok, ret, add_err = pcall(self.writer.add, self.writer, item.name, result, true)
                if not add_ok or ret == false then
                    self.failed = self.failed + 1
                    self.aborted = true
                    local add_msg = add_ok and (add_err or "zip add failed") or tostring(ret)
                    logger.err("CBZBatchWriter: ZIP add failed:", item.name, add_msg)

                    if self.params.on_progress then
                        pcall(self.params.on_progress, self.completed, self.total, index, item, false, add_msg, retries_used)
                    end
                    should_abort = true
                else
                    self.succeeded = self.succeeded + 1
                    if self.params.on_progress then
                        pcall(self.params.on_progress, self.completed, self.total, index, item, true, nil, retries_used)
                    end
                end
            end
        end

        if should_abort and self.channel then
            self.channel:clearPending("cbz_aborted")
        end
        remaining = remaining - 1
        if remaining <= 0 then
            self:_finalize(self.aborted)
        end
    end

    for index, item in ipairs(self.images) do
        local task = self.channel:submit(function()
            if type(item) ~= "table" then error("invalid item", 0) end
            if item.data ~= nil then return item.data end
            local url = item.url
            if type(url) ~= "string" or url == "" then error("missing url", 0) end
            local data = downimg(url, item)
            if type(data) ~= "string" or #data == 0 then error("empty image data", 0) end
            return data
        end, {
            engine = "process",
            result_codec = "buffer",
            timeout = item_timeout,
        })
        task:on("start", function()
            if self.params.on_item_start then
                pcall(self.params.on_item_start, index, item, (task.retry and task.retry.current) or 0)
            end
        end)
        task:on("done", function(ok, res)
            handle_item_end(index, item, ok, res, (task.retry and task.retry.current) or 0)
        end)
    end
    return true
end

function M:cancel()
    if self.finished then return false end
    self.aborted = true
    if self._async_task and not self._async_task:is_done() then
        self._async_task:cancel("cbz_cancelled")
    end
    if self.channel then
        self.channel:clearPending("cbz_cancelled")
    end
    return true
end

function M:getStatus()
    local status = {
        output = self.output,
        total = self.total,
        completed = self.completed,
        succeeded = self.succeeded,
        failed = self.failed,
        aborted = self.aborted,
        finished = self.finished,
    }

    if self.channel then
        local busy, queued, active = self.channel:hasTasks()
        status.busy = busy
        status.queued = queued
        status.active = active
    else
        status.busy = false
        status.queued = 0
        status.active = 0
    end
    return status
end

function M.from_urls(filePath, img_sources, check_running_callback, opts)
    if type(filePath) ~= "string" or filePath == "" then
        error("Cbz param error: invalid filePath")
    end
    if type(img_sources) ~= "table" or #img_sources == 0 then
        error("Cbz param error: invalid img_sources")
    end
    opts = opts or {}
    local max_workers = math.max(1, math.floor(tonumber(opts.max_workers) or 4))
    local total_items = #img_sources
    local desc = opts.chapter_desc or (opts.comic_info and opts.comic_info.name) or filePath

    local t_cbz_start = Probe.start("Chapter", "CBZ打包", desc, string.format("(%dP, workers=%d)", total_items, max_workers))

    if util.fileExists(filePath) then
        Probe.fail("Chapter", "CBZ目标文件已存在", desc, t_cbz_start, "exist target file")
        error('exist target file, cancelled')
    end

    local cbz_path_tmp = filePath .. '.downloading'
    if util.fileExists(cbz_path_tmp) then
        if type(check_running_callback) == "function" and check_running_callback() then
            Probe.retry("Chapter", "CBZ已取消", desc, t_cbz_start, "Other threads downloading")
            error("Other threads downloading, cancelled")
        else
            util.removeFile(cbz_path_tmp)
        end
    end
    local new_ok, writer = pcall(ZipWrite.new, ZipWrite)
    if not new_ok or not writer then
        Probe.fail("Chapter", "CBZ初始化失败", desc, t_cbz_start, tostring(writer))
        error("CreateCBZ init zip backend err: " .. tostring(writer))
    end
    local open_ok, open_err = writer:open(cbz_path_tmp)
    if not open_ok then
        pcall(writer.close, writer)
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ打开失败", desc, t_cbz_start, tostring(open_err))
        error("CreateCBZ cbz:open err: " .. cbz_path_tmp .. (open_err and (": " .. tostring(open_err)) or ""))
    end

    local mimetype_ok, mimetype_err = writer:add("mimetype", "application/vnd.comicbook+zip", true)
    if not mimetype_ok then
        pcall(writer.close, writer)
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ写入mimetype失败", desc, t_cbz_start, tostring(mimetype_err))
        error("CreateCBZ write mimetype err: " .. tostring(mimetype_err))
    end

    local succeeded = 0
    local completed = 0
    local failed = 0
    local strict = (opts.allow_failed == false)
    local max_retries = math.max(0, math.floor(tonumber(opts.max_retries) or 0))
    local ok_copas, copas = pcall(require, "Legado.vendor.copas")
    local function is_cancelled()
        if opts.ctx and opts.ctx.is_cancelled and opts.ctx.is_cancelled() then
            return true
        end
        return type(check_running_callback) == "function" and check_running_callback() == true
    end
    local function sleep_backoff(sec)
        if ok_copas and copas.running and coroutine.running() then
            copas.sleep(sec)
        else
            local ok_sock, sock = pcall(require, "socket")
            if ok_sock and sock and sock.sleep then sock.sleep(sec) end
        end
    end
    local function abort(msg)
        pcall(writer.close, writer)
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ失败", desc, t_cbz_start, tostring(msg))
        error(msg)
    end

    local function download_one(i, img_src)
        if is_cancelled() then
            error("Other threads downloading, cancelled")
        end
        local t_img_start = H.timestamp()
        local url = img_src
        local custom_name = nil
        if type(img_src) == "table" then
            url = img_src.url
            custom_name = img_src.name
        end
        if type(url) ~= "string" or url == "" then
            if strict then error(string.format("CreateCBZ invalid url at index %d", i)) end
            logger.warn("CreateCBZ: invalid url at index", i)
            return false
        end
        local imgdata, img_extension
        for attempt = 0, max_retries do
            if is_cancelled() then
                error("Other threads downloading, cancelled")
            end
            imgdata, img_extension = ImageUtil.download_image(url, {
                timeout = opts.timeout,
                headers = opts.headers,
            })
            if imgdata then break end
            if attempt < max_retries then
                sleep_backoff(0.5 * (1.5 ^ attempt))
            end
        end
        if not imgdata then
            if strict then error(string.format("CreateCBZ download err: %s", tostring(img_extension))) end
            logger.dbg('CreateCBZ download err:', url, tostring(img_extension))
            Probe.retry("Chapter", "图片下载跳过", string.format("%d.img", i), t_img_start, string.format("原因: %s [进度 %d/%d]", tostring(img_extension), i, total_items))
            return false
        end

        local img_name
        if custom_name and custom_name ~= "" then
            img_name = custom_name
        else
            img_name = string.format("%d.%s", i, img_extension)
        end
        if not valid_entry_name(img_name) then
            if strict then error("CreateCBZ invalid zip entry name: " .. img_name) end
            logger.warn("CreateCBZ: invalid entry name skipped:", img_name)
            return false
        end

        return {
            name = img_name,
            data = imgdata,
            t_start = t_img_start,
        }
    end

    local function write_one(entry)
        completed = completed + 1
        if not entry then
            failed = failed + 1
            if type(opts.on_progress) == "function" then pcall(opts.on_progress, completed, total_items) end
            return
        end
        local add_ok, add_err = writer:add(entry.name, entry.data, true)
        if not add_ok then
            error(string.format("CreateCBZ zip add err: %s (%s)", entry.name, tostring(add_err)))
        end
        succeeded = succeeded + 1
        if type(opts.on_progress) == "function" then pcall(opts.on_progress, completed, total_items) end
        Probe.done("Chapter", "图片落盘", entry.name, entry.t_start, "200 OK", Probe.format_bytes(#entry.data), string.format("进度 %d/%d", succeeded, total_items))
    end

    local threads = {}
    local ok, err = pcall(function()
        if not ok_copas or max_workers == 1 or total_items == 1 then
            for i, src in ipairs(img_sources) do write_one(download_one(i, src)) end
            return
        end

        local in_copas = copas.running and coroutine.running() ~= nil
        local waiter = in_copas and coroutine.running() or nil
        local ready, next_page, failure = {}, 1, nil
        local function fetch(i)
            local success, entry = pcall(download_one, i, img_sources[i])
            if success then ready[i] = entry else failure = tostring(entry) end
            if waiter then copas.wakeup(waiter) end
        end
        for i = 1, total_items do
            while next_page <= total_items and next_page < i + max_workers do
                threads[next_page] = copas.addnamedthread("cbz_page_" .. next_page, fetch, next_page)
                next_page = next_page + 1
            end
            while ready[i] == nil and not failure do
                if is_cancelled() then
                    failure = "Other threads downloading, cancelled"
                    break
                end
                if in_copas then copas.sleep(0.05) else copas.step(0.2) end
            end
            if failure then error(failure) end
            write_one(ready[i])
            ready[i], threads[i] = nil, nil
        end
    end)
    if not ok then
        for _, thread in pairs(threads) do copas.removethread(thread) end
        abort(tostring(err))
    end

    if succeeded > 0 then
        local comic_ok, comic_err = writer:add("ComicInfo.xml", ZipUtil.createComicInfo(opts.comic_info, succeeded), true)
        if not comic_ok then
            abort("CreateCBZ: ComicInfo.xml add failed: " .. tostring(comic_err))
        end
    end
    local close_ok, close_err = writer:close()
    if not close_ok then
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ关闭失败", desc, t_cbz_start, tostring(close_err))
        error("CreateCBZ cbz:close err: " .. tostring(close_err))
    end
    if succeeded == 0 then
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ无图片成功", desc, t_cbz_start, "no image downloaded")
        error("CreateCBZ: no image downloaded")
    end
    if util.fileExists(filePath) then
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ目标文件已存在", desc, t_cbz_start, "exist target file")
        error('exist target file, cancelled')
    end
    local ok_rename, rename_err = os.rename(cbz_path_tmp, filePath)
    if not ok_rename then
        if util.fileExists(cbz_path_tmp) then util.removeFile(cbz_path_tmp) end
        Probe.fail("Chapter", "CBZ重命名失败", desc, t_cbz_start, tostring(rename_err))
        error(string.format("CreateCBZ rename err: %s", tostring(rename_err)))
    end

    local cbz_sz = FS.getFileSize(filePath)
    Probe.done("Chapter", "CBZ完成", desc, t_cbz_start, "200 OK", Probe.format_bytes(cbz_sz), string.format("%d/%dP", succeeded, total_items))
    return filePath, {
        total = total_items,
        completed = completed,
        succeeded = succeeded,
        failed = failed,
    }
end

function M:from_urls_async(params)
    if type(params) ~= "table" then return nil, "missing params" end
    if self.channel or self.writer or self._async_task then
        return nil, "CBZ writer is already running"
    end
    local filePath = params.output
    local img_sources = params.images
    local opts = params.opts or {}
    local on_finish = params.on_finish

    if type(filePath) ~= "string" or filePath == "" then return nil, "missing output" end
    if type(img_sources) ~= "table" or #img_sources == 0 then return nil, "missing images" end

    local valid_sources = {}
    local strict = (opts.allow_failed == false)
    for i, src in ipairs(img_sources) do
        local url = src
        local custom_name = nil
        if type(src) == "table" then
            url = src.url
            custom_name = src.name
        end
        if type(url) ~= "string" or url == "" then
            if strict then return nil, string.format("invalid image url at index %d", i) end
            logger.warn("from_urls_async: invalid url at index", i)
        else
            local name = (custom_name and custom_name ~= "") and custom_name or string.format("%d.img", i)
            if not valid_entry_name(name) then
                if strict then return nil, "invalid zip entry name: " .. name end
                logger.warn("from_urls_async: invalid entry name skipped:", name)
            else
                table.insert(valid_sources, custom_name and { url = url, name = custom_name } or url)
            end
        end
    end
    if #valid_sources == 0 then return nil, "no valid image urls" end

    self.output = filePath
    self.total = #valid_sources + 1
    self.completed = 0
    self.succeeded = 0
    self.failed = 0
    self.aborted = false
    self.finished = false

    local max_workers = math.max(1, math.floor(tonumber(opts.max_workers) or 4))
    local max_retries = math.max(0, math.floor(tonumber(opts.max_retries) or 2))
    local item_timeout = tonumber(opts.timeout)
    local total_timeout = item_timeout
        and math.max(120, item_timeout * math.max(2, math.ceil(#valid_sources / max_workers)))
        or 1200

    self.channel_name = params.channel_name or ("cbz_writer_" .. tostring(self))
    self.channel = TaskQueue.channel(self.channel_name, { max_workers = 1 })

    local task = self.channel:submit(function(ctx)
        local _, stats = M.from_urls(filePath, valid_sources, nil, {
            max_workers = max_workers,
            max_retries = max_retries,
            timeout = item_timeout,
            headers = opts.headers,
            allow_failed = (opts.allow_failed ~= false),
            comic_info = opts.comic_info,
            chapter_desc = opts.chapter_desc,
            ctx = ctx,
            on_progress = function(done, total)
                if ctx and ctx.progress then
                    ctx.progress(done / math.max(1, total), tostring(done))
                end
            end,
        })
        return stats
    end, {
        engine = "process",
        timeout = total_timeout,
    })
    self._async_task = task

    task:on("progress", function(ratio, msg)
        if self.finished then return end
        if type(params.check_running) == "function" and params.check_running() then
            self:cancel()
            return
        end
        local done = tonumber(msg) or math.floor((tonumber(ratio) or 0) * #valid_sources + 0.5)
        self.completed = math.min(self.total, done + 1)
        if type(params.on_progress) == "function" then
            pcall(params.on_progress, self.completed, self.total)
        end
    end)

    task:on("done", function(ok, res)
        if self.finished then return end
        self.finished = true
        self._async_task = nil

        local success = (ok == true and type(res) == "table" and not self.aborted and (res.succeeded or 0) > 0)
        if success then
            self.completed = (res.completed or #valid_sources) + 1
            self.succeeded = (res.succeeded or 0) + 1
            self.failed = res.failed or 0
        elseif type(res) == "table" then
            self.completed = (res.completed or self.completed)
            self.succeeded = (res.succeeded or 0)
            self.failed = (res.failed or self.failed)
        end

        if self.channel then
            local channel_name = self.channel_name
            self.channel = nil
            self.channel_name = nil
            if channel_name then
                pcall(TaskQueue.destroyChannel, channel_name)
            end
        end

        if type(on_finish) == "function" then
            pcall(on_finish, not success, {
                output = filePath,
                success = success,
                total = self.total,
                completed = self.completed,
                succeeded = self.succeeded,
                failed = self.failed,
            })
        end
    end)

    return true
end

return M