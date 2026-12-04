local Reader = require("Legado.spore.local.parser")
local TaskProg = require("Legado.task.Progress")
local MessageBox = require("Legado/MessageBox")
local Preview = require("Legado.spore.local.html_dialog")
local ReviewLink = require("Legado.Helper.ReviewLink")
local M = {}
local RESOURCE_REQUESTS = 32
local RESOURCE_BYTES = 16 * 1024 * 1024
local RESOURCE_SECONDS = 15

local COMMENTS_CSS = [[
@page { margin: 0; }
body { margin: 0; padding: 0; color: #000; line-height: 1.4; }
.legado-comments h2 { font-size: 1.2em; margin: 0 0 0.6em; }
.legado-comments h3 { font-size: 1em; margin: 1em 0 0.4em; border-bottom: 2px solid #555; }
.legado-comments blockquote { margin: 0.6em 0; padding: 0.5em 0.7em; border-left: 3px solid #777; color: #444; }
.comment-item { margin: 0.8em 0; padding: 0 0.2em 0.8em; border-bottom: 1px solid #aaa; }
.comment-header, .comment-username { font-weight: bold; }
.comment-index { font-weight: normal; color: #666; }
.comment-tag { font-size: 0.8em; font-weight: normal; border: 1px solid #888; padding: 0 0.2em; }
.comment-content { margin: 0.45em 0 0.6em; line-height: 1.6; overflow-wrap: break-word; }
.comment-meta, .comment-footer { font-size: 0.8em; color: #555; }
.reply-list { margin-left: 1em; border-left: 1px solid #aaa; padding-left: 0.5em; }
button, input, select, img, iframe, .loading, .loading-more { display: none; }
]]

function M.fetch(reference, extension_source, extension_url)
    if type(reference) ~= "table" then return nil, "无效评论链接" end
    local Backend = require("Legado/Backend")
    local book = Backend:getBookInfoCache(reference.book_cache_id)
    local chapter = Backend.dbManager:getChapterInfo(reference.book_cache_id, reference.chapters_index)
    if type(book) ~= "table" or not book.origin or type(chapter) ~= "table" or not chapter.book_cache_id then
        return nil, "评论所属章节不存在"
    end
    chapter = Backend:getCacheChapterFilePath(chapter, true)
    local file = chapter and chapter.cacheFilePath and io.open(chapter.cacheFilePath, "rb")
    if not file then return nil, "请刷新章节后重试" end
    local html = file:read(16 * 1024 * 1024 + 1)
    file:close()
    if not html or #html > 16 * 1024 * 1024 then return nil, "章节缓存过大" end
    local action, neighbors = ReviewLink.read_action(html, reference.id, reference, true)
    if not action then return nil, "请刷新章节后重试" end
    local raw = Backend.dbManager:getBookSourceByUrl(book.book_self_id or Backend:getCurrentBookShelfId(), book.origin)
    local browser, render_session
    if action.kind == "url" then
        render_session = type(raw) == "table" and raw.session or nil
        browser = {url = action.value, title = action.title or "评论", html = ""}
    else
        if type(raw) ~= "table" then return nil, "评论所属书源不存在" end
        local source = require("Legado.spore.local.book_source").new(raw)
        render_session = source.session
        chapter.index = reference.chapters_index
        chapter.url = chapter.chapterUrl or chapter.url
        book.variable = chapter.bookVariable or book.variable
        local result = Reader.execute(source:json(), {
            api = 2, op = "click", session = source.session,
            params = {action = action.value, book = book, chapter = chapter},
            options = {timeoutMs = 20000},
        })
        browser = type(result) == "table" and result.ok == true and type(result.data) == "table" and result.data.browser
        if browser and type(result.session) == "table" then render_session = result.session end
    end
    if type(browser) ~= "table" then return nil, "评论动作执行失败，请刷新章节后重试" end
    local target = browser.url or ""
    if target ~= "" and not ReviewLink.http_url(target) then return nil, "无效评论地址" end
    if target == "" and (type(browser.html) ~= "string" or browser.html == "") then return nil, "无评论内容" end
    if extension_source == nil and target ~= "" then
        extension_source, extension_url = require("Legado.spore.local.review_ext").select(book.origin, target)
    end
    local params = {url = target, title = browser.title or "评论", html = browser.html or ""}
    local function request(source, op, session, request_params)
        local response = Reader.execute(source, {
            api = 2, op = op, session = session, params = request_params,
            options = {timeoutMs = 35000, scriptTimeoutMs = 0, renderTimeoutMs = 0},
        })
        if type(response) == "table" and response.ok == true and type(response.data) == "table" then
            return response.data, response.meta
        end
    end

    local load_error = "书评加载失败，请稍后重试"
    local preview
    if target ~= "" and type(extension_source) == "table" then
        local data, meta = request(extension_source, "content", nil, {
            url = extension_url or target, title = params.title, html = params.html, output = "html",
        })
        local html = data and data.content
        if type(html) ~= "string" or not html:find("%S") then return nil, load_error end
        if type(meta) == "table" and meta.fallback == true then
            return nil, "未能提取书评内容，请检查书评规则"
        end
        local status = html:match('^%s*<section class="legado%-comments" data%-legado%-review%-status="([%w_]+)">')
        if status == "failed" then return nil, load_error end
        if status ~= "unsupported" then
            preview = {
                html = html,
                url = type(meta) == "table" and meta.finalUrl or target,
                dialog_title = params.title,
            }
        end
    end
    if not preview then
        local data = request({bookSourceUrl = book.origin, bookSourceName = "评论"}, "preview", render_session, params)
        preview = data and data.preview
        if type(preview) ~= "table" or type(preview.html) ~= "string" or not preview.html:find("%S") then
            return nil, load_error
        end
        preview.dialog_title = "评论网页预览：" .. params.title
    end
    preview.css = COMMENTS_CSS
    local ok, prepared = pcall(function()
        local cache = require("Legado.resource_cache.store").new{
            root = require("Legado.Helper.Env").getTempDirectory(),
            download = require("Legado.resource_cache.downloader").new(),
            limits = {
                max_requests = RESOURCE_REQUESTS,
                max_bytes = RESOURCE_BYTES,
                deadline = os.time() + RESOURCE_SECONDS,
            },
        }
        return require("Legado.spore.local.resources.localizer").new(cache):prepare(preview, {skip_images = true})
    end)
    return ok and prepared or preview, nil, neighbors
end

local function show(reference, extension_source, extension_url, current)
    if current and (current.closed or current.review_loading) then return end
    if not require("ui/network/manager"):isConnected() then
        MessageBox:notice("网络未连接")
        return
    end
    local Backend = require("Legado/Backend")
    local runnable = (Backend and Backend.async)
        and Backend.async:fetchChapterReview(reference, extension_source, extension_url)
        or function()
            local preview, err, neighbors = M.fetch(reference, extension_source, extension_url)
            return { preview = preview, error = err, neighbors = neighbors }
        end
    if current then current.review_loading = true end
    TaskProg.loading("正在加载评论", runnable, function(ok, result)
        if current then
            current.review_loading = nil
            if current.closed then return end
        end
        if not ok and result == "cancelled" then return end
        if ok and type(result) == "table" and type(result.preview) == "table" then
            local neighbors = type(result.neighbors) == "table" and result.neighbors or {}
            local function navigate(id)
                if not id then return end
                return function(dialog)
                    show({book_cache_id = reference.book_cache_id,
                        chapters_index = reference.chapters_index, id = id}, nil, nil, dialog)
                end
            end
            if current then current:onClose() end
            Preview.show(result.preview, {previous = navigate(neighbors.previous), next = navigate(neighbors.next)})
        else
            local message = ok and type(result) == "table" and result.error
            message = type(message) == "string" and message or "书评加载失败，请稍后重试"
            if current then
                MessageBox:error(message)
            else
                MessageBox:confirm(message, function(retry)
                    if retry then show(reference, extension_source, extension_url) end
                end, {ok_text = "重试", cancel_text = "关闭"})
            end
        end
    end, { silent_cancel = true })
end

M.show = show
return M
