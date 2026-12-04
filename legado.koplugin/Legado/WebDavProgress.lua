local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local json = require("json")
local ltn12 = require("ltn12")
local mime = require("mime")
local Http = require("Legado.Helper.Http")
local Probe = require("Legado.Helper.Probe")

local M = {}

local function trim_slashes(s)
    return type(s) == "string" and (s:gsub("^/+", ""):gsub("/+$", "")) or ""
end

local function rtrim_slashes(s)
    return type(s) == "string" and (s:gsub("/+$", "")) or ""
end

function M.urlEncodePath(path)
    if type(path) ~= "string" then return "" end
    return (path:gsub("([^%w%/%-%.%_%~%!%*%'%(%)])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function M.normalizeFilename(book_name, author)
    local raw = string.format("%s_%s", tostring(book_name or ""), tostring(author or ""))
    return (raw:gsub('[\\/:*?"<>|]', "_")) .. ".json"
end

function M.getCloudStorageSettingsPath()
    return DataStorage:getSettingsDir() .. "/cloudstorage.lua"
end

function M.listServers()
    local ok, cs = pcall(LuaSettings.open, LuaSettings, M.getCloudStorageSettingsPath())
    if not ok or not cs then return {} end
    local servers = cs:readSetting("cs_servers") or {}
    local result = {}
    for _, srv in ipairs(servers) do
        if type(srv) == "table" and srv.type == "webdav"
                and type(srv.address) == "string" and srv.address ~= "" then
            result[#result + 1] = {
                name = srv.name or srv.address,
                address = srv.address,
                username = srv.username or "",
                password = srv.password or "",
                url = srv.url or "",
            }
        end
    end
    return result
end

function M.resolveServer(server_name)
    if type(server_name) ~= "string" or server_name == "" then
        return nil, "未选择 WebDAV 服务器"
    end
    for _, srv in ipairs(M.listServers()) do
        if srv.name == server_name then
            return srv
        end
    end
    return nil, "未找到 WebDAV 服务器：" .. server_name
end

local function dir_segments(server, subdir)
    local parts = {}
    local srv_path = trim_slashes(server.url)
    if srv_path ~= "" then parts[#parts + 1] = srv_path end
    local sub_path = trim_slashes(subdir)
    if sub_path ~= "" then parts[#parts + 1] = sub_path end
    parts[#parts + 1] = "bookProgress"
    return table.concat(parts, "/")
end

function M.buildProgressUrl(server, subdir, book_name, author)
    local base = rtrim_slashes(server.address)
    local dir_rel = M.urlEncodePath(dir_segments(server, subdir))
    local dir_url = base .. "/" .. dir_rel .. "/"
    local filename = M.normalizeFilename(book_name, author):gsub("[\t\n\f\r]", "")
    local segment = filename:gsub("[%% #&()+,;=@%^`{}%z\1-\31\127\128-\255]", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return dir_url .. segment, dir_url
end

function M.buildProgressPayload(bookinfo, chapter)
    return {
        name = bookinfo.name or "",
        author = bookinfo.author or "",
        durChapterIndex = chapter.chapters_index,
        durChapterPos = 0,
        durChapterTime = os.time() * 1000,
        durChapterTitle = chapter.name or "",
    }
end

local function build_headers(server, body)
    local headers = {}
    if (server.username and server.username ~= "") or (server.password and server.password ~= "") then
        headers["Authorization"] = "Basic " .. mime.b64((server.username or "") .. ":" .. (server.password or ""))
    end
    if body then
        headers["Content-Type"] = "application/json; charset=utf-8"
        headers["Content-Length"] = #body
    end
    return headers
end

local function webdav_request(method, url, server, body)
    return Http({
        url = url,
        method = method,
        headers = build_headers(server, body),
        source = body and ltn12.source.string(body) or nil,
        raw_response = true,
        timeout = { 15, 20 },
    })
end

local function ensure_remote_dirs(server, subdir, dir_url)
    Probe.event("Progress", "webdav_mkcol", dir_url)
    local ok, resp = webdav_request("MKCOL", dir_url, server, nil)
    if ok and resp and resp.code ~= 409 then
        return
    end
    local cur = rtrim_slashes(server.address)
    for seg in dir_segments(server, subdir):gmatch("[^/]+") do
        cur = cur .. "/" .. M.urlEncodePath(seg)
        webdav_request("MKCOL", cur .. "/", server, nil)
    end
end

function M.upload(server, subdir, progress_tbl)
    if type(server) ~= "table" or type(progress_tbl) ~= "table" then
        return { type = "ERROR", message = "WebDAV 上传参数无效" }
    end
    local ok_json, body = pcall(json.encode, progress_tbl)
    if not ok_json or type(body) ~= "string" then
        return { type = "ERROR", message = "进度序列化失败" }
    end
    local file_url, dir_url = M.buildProgressUrl(server, subdir, progress_tbl.name, progress_tbl.author)
    local ok, resp = webdav_request("PUT", file_url, server, body)
    if not ok then
        return { type = "ERROR", message = tostring(resp) }
    end
    local code = resp.code
    if code == 404 or code == 409 then
        ensure_remote_dirs(server, subdir, dir_url)
        ok, resp = webdav_request("PUT", file_url, server, body)
        if not ok then
            return { type = "ERROR", message = tostring(resp) }
        end
        code = resp.code
    end
    if type(code) == "number" and code >= 200 and code < 300 then
        return { type = "SUCCESS", code = code }
    end
    return { type = "ERROR", message = "WebDAV 上传失败 (HTTP " .. tostring(code) .. ")", code = code }
end

function M.download(server, subdir, book_name, author)
    if type(server) ~= "table" then
        return { type = "ERROR", message = "WebDAV 下载参数无效" }
    end
    local file_url = M.buildProgressUrl(server, subdir, book_name, author)
    local ok, resp = webdav_request("GET", file_url, server, nil)
    if not ok then
        return { type = "ERROR", message = tostring(resp) }
    end
    local code = resp.code
    if code == 404 or code == 409 then
        return { type = "NOT_FOUND", message = "远端暂无该书进度", code = code }
    end
    if type(code) ~= "number" or code < 200 or code >= 300 then
        return { type = "ERROR", message = "WebDAV 拉取失败 (HTTP " .. tostring(code) .. ")", code = code }
    end
    local ok_dec, data = pcall(json.decode, resp.data or "")
    if not ok_dec or type(data) ~= "table" or type(data.durChapterIndex) ~= "number" then
        return { type = "ERROR", message = "远端进度格式无效" }
    end
    return { type = "SUCCESS", data = data, code = code }
end

function M.uploadChapter(backend, chapter, bookinfo)
    if type(chapter) ~= "table" or type(chapter.chapters_index) ~= "number" then
        return { type = "ERROR", message = "无效的章节信息" }
    end
    local settings = backend:getSettings()
    local server, err = M.resolveServer(settings and settings.webdav_server_name)
    if not server then
        return { type = "ERROR", message = err, code = "SERVER_NOT_FOUND" }
    end
    bookinfo = bookinfo or (chapter.book_cache_id and backend:getBookInfoCache(chapter.book_cache_id))
    if type(bookinfo) ~= "table" or type(bookinfo.name) ~= "string" or bookinfo.name == "" then
        return { type = "ERROR", message = "未获取到书籍信息" }
    end
    local label = string.format("%s#ch%d", bookinfo.name, chapter.chapters_index)
    local t_start = Probe.start("Progress", "webdav_upload", label)
    local res = M.upload(server, settings and settings.webdav_subdir, M.buildProgressPayload(bookinfo, chapter))
    if type(res) == "table" and res.type == "SUCCESS" then
        Probe.done("Progress", "webdav_upload", label, t_start, res.code or 200, "OK")
    else
        Probe.fail("Progress", "webdav_upload", label, t_start, type(res) == "table" and res.message or "error")
    end
    return res
end

function M.pullBook(backend, bookinfo, opts)
    if type(bookinfo) ~= "table" or type(bookinfo.name) ~= "string" or bookinfo.name == "" then
        return { type = "ERROR", message = "未获取到书籍信息" }
    end
    local settings = backend:getSettings()
    local server, err = M.resolveServer(settings and settings.webdav_server_name)
    if not server then
        return { type = "ERROR", message = err, code = "SERVER_NOT_FOUND" }
    end
    local label = bookinfo.name
    local t_start = Probe.start("Progress", "webdav_pull", label)
    local res = M.download(server, settings and settings.webdav_subdir, bookinfo.name, bookinfo.author)
    if type(res) ~= "table" or res.type ~= "SUCCESS" or type(res.data) ~= "table" then
        if type(res) == "table" and res.type == "NOT_FOUND" then
            Probe.done("Progress", "webdav_pull", label, t_start, 404, "NOT_FOUND")
        else
            Probe.fail("Progress", "webdav_pull", label, t_start, type(res) == "table" and res.message or "error")
        end
        return res
    end
    local remote = res.data
    local book_cache_id = bookinfo.cache_id
    local should_apply = true
    local cur_idx
    if book_cache_id and type(opts) == "table" and opts.only_if_newer then
        local current = backend:getBookInfoCache(book_cache_id)
        if type(current) == "table" and type(current.durChapterIndex) == "number" then
            cur_idx = current.durChapterIndex
            if remote.durChapterIndex < cur_idx then
                should_apply = false
            elseif remote.durChapterIndex == cur_idx then
                should_apply = (tonumber(remote.durChapterTime) or 0) > (tonumber(current.durChapterTime) or 0)
            end
        end
    end
    if should_apply then
        local updated = book_cache_id and backend.dbManager and backend.dbManager:updateReadingProgress(
            backend:getCurrentBookShelfId(),
            book_cache_id,
            remote.durChapterIndex,
            remote.durChapterTitle or bookinfo.durChapterTitle,
            remote.durChapterPos,
            remote.durChapterTime
        )
        if not updated then
            local message = "远端进度已读取，但未能写入本地书架"
            Probe.fail("Progress", "webdav_pull", label, t_start, message)
            return { type = "ERROR", message = message, applied = false }
        end
    end
    local summary = should_apply
        and string.format("ch%d(applied)", remote.durChapterIndex)
        or string.format("ch%d(skipped<=%s)", remote.durChapterIndex, tostring(cur_idx))
    Probe.done("Progress", "webdav_pull", label, t_start, res.code or 200, summary)
    return { type = "SUCCESS", data = remote, applied = should_apply }
end

function M.buildSettingsItems(update_menu_fn)
    local util = require("util")
    local UIManager = require("ui/uimanager")
    local Backend = require("Legado/Backend")
    local MessageBox = require("Legado/MessageBox")

    local function save_setting(key, value, menu_def, ok_notice)
        local updated = util.tableDeepCopy(Backend:getSettings())
        updated[key] = value
        Backend:HandleResponse(Backend:saveSettings(updated), function()
            if update_menu_fn then update_menu_fn(menu_def) end
            if ok_notice then MessageBox:notice(ok_notice) end
        end, function(err)
            MessageBox:error("设置失败：", tostring(err))
        end)
    end

    local function build_server_items()
        local server_items = {}
        for _, srv in ipairs(M.listServers()) do
            server_items[#server_items + 1] = {
                text = srv.name,
                checked_func = function()
                    return Backend:getSettings().webdav_server_name == srv.name
                end,
                callback = function(menu_def)
                    save_setting("webdav_server_name", srv.name, menu_def, "已选择：" .. srv.name)
                end,
            }
        end
        if #server_items == 0 then
            server_items[1] = {
                text = "暂无 WebDAV 配置",
                enabled_func = function() return false end,
            }
        end
        server_items[#server_items + 1] = {
            text = "管理配置",
            separator = true,
            callback = function()
                local ok_cs, CloudStorage = pcall(require, "apps/cloudstorage/cloudstorage")
                if ok_cs and CloudStorage and CloudStorage.new then
                    UIManager:show(CloudStorage:new{})
                else
                    MessageBox:info("请在 KOReader「云存储」中配置 WebDAV")
                end
            end,
        }
        return server_items
    end

    local items = {
        {
            text = "WebDAV 同步",
            help_text = "通过 WebDAV 同步阅读进度（兼容 Legado 安卓），复用 KOReader 云存储配置。",
            checked_func = function()
                return Backend:getSettings().webdav_sync_enabled == true
            end,
            callback = function(menu_def)
                local settings = Backend:getSettings()
                local enabled = settings.webdav_sync_enabled ~= true
                if enabled and (type(settings.webdav_server_name) ~= "string" or settings.webdav_server_name == "") then
                    return MessageBox:info("请先选择 WebDAV 服务器")
                end
                save_setting("webdav_sync_enabled", enabled, menu_def)
            end,
        },
        {
            text_func = function()
                local name = Backend:getSettings().webdav_server_name
                if type(name) ~= "string" or name == "" then
                    return "WebDAV 服务器：未选择"
                end
                local ok = M.resolveServer(name) ~= nil
                return "WebDAV 服务器：" .. name .. (ok and "" or "（已失效）")
            end,
            sub_item_table_func = build_server_items,
        },
        {
            text_func = function()
                local sub = Backend:getSettings().webdav_subdir
                return "WebDAV 子目录：" .. ((type(sub) == "string" and sub ~= "") and sub or "默认")
            end,
            keep_menu_open = true,
            callback = function(menu_def)
                local InputDialog = require("ui/widget/inputdialog")
                local dialog
                dialog = InputDialog:new{
                    title = "子目录（可选）",
                    input = Backend:getSettings().webdav_subdir or "",
                    input_hint = "留空则使用云存储目录",
                    buttons = {{
                        {
                            text = "取消",
                            callback = function() UIManager:close(dialog) end,
                        },
                        {
                            text = "确定",
                            is_enter_default = true,
                            callback = function()
                                local val = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                                UIManager:close(dialog)
                                save_setting("webdav_subdir", val ~= "" and val or nil, menu_def)
                            end,
                        },
                    }},
                }
                UIManager:show(dialog)
                dialog:onShowKeyboard()
            end,
        },
    }

    local cur_name = Backend:getSettings().webdav_server_name
    if type(cur_name) == "string" and cur_name ~= "" then
        items[#items + 1] = {
            text = "当前配置",
            keep_menu_open = true,
            callback = function()
                local settings = Backend:getSettings()
                local name = settings.webdav_server_name
                local server = M.resolveServer(name)
                local lines = {
                    "配置：" .. tostring(name or "未选择") .. (server and "" or "（已失效）"),
                    "状态：" .. (settings.webdav_sync_enabled == true and "已开启" or "未开启"),
                }
                if server then
                    if type(server.username) == "string" and server.username ~= "" then
                        lines[#lines + 1] = "账号：" .. server.username
                    end
                    local _, dir_url = M.buildProgressUrl(server, settings.webdav_subdir, "book", "")
                    local root_url = dir_url:gsub("bookProgress/$", "")
                    lines[#lines + 1] = "目录：" .. root_url
                else
                    lines[#lines + 1] = "请重新选择服务器或检查云存储配置。"
                end
                MessageBox:info(table.concat(lines, "\n"))
            end,
        }
    end

    return items
end

return M
