local util = require("util")
local socket_url = require("socket.url")
local H = require("Legado/Helper")
local safe_pcall = require("Legado.Helper.Error").pcall
local LegadoSpec = require("Legado.spore.base")
local bookutil = require("Legado.spore.bookutil")
local Probe = require("Legado.Helper.Probe")
local TextTransformRules = require("Legado.Helper.TextTransformRules")

local M = LegadoSpec:extend{
    name = "qread",
    client = nil,
    settings = nil,
}

function M:init()
    LegadoSpec.init(self)
end

local function map_pages(count, worker_fn, concurrency)
    local results = {}
    if count <= 0 then return results end
    local CopasRuntime = require("Legado.Helper.CopasRuntime")
    local copas = (count > 1 and CopasRuntime.is_copas()) and CopasRuntime.get_loaded() or nil
    if not copas then
        for i = 1, count do
            results[i] = { worker_fn(i) }
        end
        return results
    end

    local limit = math.max(1, math.min(concurrency or 4, count))
    local next_idx = 0
    local done_workers = 0
    local waiter = coroutine.running()

    for _ = 1, limit do
        copas.addthread(function()
            while true do
                next_idx = next_idx + 1
                local idx = next_idx
                if idx > count then break end
                local ok, a, b = pcall(worker_fn, idx)
                results[idx] = ok and { a, b } or { nil, tostring(a) }
            end
            done_workers = done_workers + 1
            if done_workers >= limit and waiter then
                copas.wakeup(waiter)
            end
        end)
    end

    while done_workers < limit do
        copas.pauseforever()
    end
    return results
end

local function buildBookPayload(bookinfo)
    return {
        name = bookinfo.name,
        author = bookinfo.author or '',
        bookUrl = bookinfo.bookUrl,
        origin = bookinfo.origin,
        originName = bookinfo.originName or '',
        originOrder = bookinfo.originOrder or 0,
        durChapterIndex = bookinfo.durChapterIndex or 0,
        durChapterPos = bookinfo.durChapterPos or 0,
        durChapterTime = bookinfo.durChapterTime or 0,
        durChapterTitle = bookinfo.durChapterTitle or '',
        wordCount = bookinfo.wordCount or '',
        intro = bookinfo.intro or '',
        totalChapterNum = bookinfo.totalChapterNum or 0,
        kind = bookinfo.kind or '',
        type = bookinfo.type or 0,
    }
end

local function resolveProxyUrl(self, raw_url)
    local server_address = (self.settings and self.settings.server_address or ""):gsub("/+$", "")
    if string.sub(raw_url, 1, 1) == "/" then
        return socket_url.absolute(server_address, raw_url), true
    end
    if string.sub(raw_url, 1, 8) == "baseurl/" then
        local url_path = string.sub(raw_url, 8)
        if string.sub(url_path, 1, 1) ~= "/" then url_path = "/" .. url_path end
        return server_address .. url_path, true
    end
    return server_address .. '/proxypng?url=' .. util.urlEncode(raw_url), false
end

function M:reader3Login()
    local socketutil = require("socketutil")
    local reader3_un = self.settings.reader3_un
    local reader3_pwd = self.settings.reader3_pwd

    if not (H.is_str(reader3_un) and H.is_str(reader3_pwd) and
            reader3_pwd ~= "" and reader3_un ~= "") then
        return false, '认证信息设置不全'
    end

    local server_address = self.settings and self.settings.server_address or ""
    local full_url = string.format("%s/login", tostring(server_address))
    local t_start = Probe.start("Spore", "login", full_url, "(timeout: 8s/10s)")

    self:resetAndEnableMiddlewares(false)
    socketutil:set_timeout(8, 10)

    local status, res = safe_pcall(function()
        return self.client:login({
            username = reader3_un,
            password = reader3_pwd,
            model = "web"
        })
    end)
    socketutil:reset_timeout()

    if not status then
        local err = res and tostring(res) or '获取用户信息出错'
        Probe.fail("Spore", "login", full_url, t_start, err)
        return false, err
    end
    if not (H.is_tbl(res) and H.is_tbl(res.body)) then
        Probe.fail("Spore", "login", full_url, t_start, "返回了无效数据")
        return false, "返回了无效数据"
    end
    if not (H.is_tbl(res.body.data) and H.is_str(res.body.data.accessToken)) then
        local err_msg = '获取 Token 失败:' .. tostring(res.body.errorMsg or "")
        Probe.fail("Spore", "login", full_url, t_start, res.body.errorMsg or "Token缺失")
        return false, err_msg
    end

    Probe.done("Spore", "login", full_url, t_start, "200 OK", "Token OK")
    self:ensureTokenManager():set(res.body.data.accessToken)
    return true, res.body.data.accessToken
end

function M:_getBookshelfPage()
    return self:handleResponse(function()
        return self.client:getBookshelfPage({
            oldmd5 = "e10adc3949ba59abbe56e057f20f883e"
        })
    end, nil, {
        timeouts = {6, 10}
    }, 'getBookshelfPage')
end

function M:getBookshelfNew(callback)
    local ret, err_msg = self:_getBookshelfPage()
    if not (H.is_tbl(ret) and ret.md5) then
        return nil, err_msg and tostring(err_msg) or "未知错误"
    end
    local md5 = ret.md5
    local total_pages = tonumber(ret.page) or 1
    if total_pages < 1 then total_pages = 1 end

    local all_books = {}
    local errors = {}

    local pages = map_pages(total_pages, function(p)
        return self:handleResponse(function()
            return self.client:getBookshelfNew({
                md5 = md5,
                page = tostring(p),
            })
        end, nil, {
            timeouts = {8, 12}
        }, 'getBookshelf')
    end, 4)

    for p = 1, total_pages do
        local page_data, page_err = pages[p][1], pages[p][2]
        if H.is_tbl(page_data) then
            for _, book in ipairs(page_data) do
                table.insert(all_books, book)
            end
        else
            table.insert(errors, page_err and tostring(page_err) or string.format("获取第%d页书架失败", p))
        end
    end

    if #errors > 0 then
        return nil, table.concat(errors, "; ")
    end

    local response = {
        isSuccess = true,
        data = all_books,
    }

    if H.is_func(callback) then
        return callback(response)
    end
    return all_books
end

function M:getChapterListNew(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl)) then
        return nil, "参数错误"
    end

    local bookUrl = bookinfo.bookUrl
    local bookSourceUrl = bookinfo.bookSourceUrl or bookinfo.origin
    local bookname = H.is_str(bookinfo.name) and bookinfo.name or (H.is_str(bookinfo.bookname) and bookinfo.bookname or "")
    local needRefresh = bookinfo.refresh == true and 1 or 0
    return self:handleResponse(function()
        return self.client:getChapterListNew({
            bookSourceUrl = bookSourceUrl,
            url = bookUrl,
            needRefresh = needRefresh,
            useReplaceRule = 1,
            bookname = bookname,
        })
    end, callback, {
        timeouts = {10, 18}
    }, 'getChapterList')
end

function M:getBookContentNew(chapter, callback)
    if not (H.is_tbl(chapter) and H.is_str(chapter.bookUrl) and H.is_num(chapter.chapters_index)) then
        return nil, 'getBookContent参数错误'
    end

    local bookUrl = chapter.bookUrl
    local down_chapters_index = chapter.chapters_index
    local bookSourceUrl = chapter.bookSourceUrl or chapter.origin
    local bookname = H.is_str(chapter.name) and chapter.name or ""

    local ret, err_msg = self:handleResponse(function()
        return self.client:getBookContentNew({
            url = bookUrl,
            index = down_chapters_index,
            bookSourceUrl = bookSourceUrl,
            useReplaceRule = 1,
            bookname = bookname,
            type = 0,
        })
    end, callback, {
        timeouts = {18, 25}
    }, 'getBookContent')

    if not H.is_tbl(ret) then
        return nil, err_msg and tostring(err_msg) or "未知错误"
    end
    return ret.text or "null"
end

function M:_getBookSourcesPage()
    return self:handleResponse(function()
        return self.client:getBookSourcesPage({
            oldmd5 = "e10adc3949ba59abbe56e057f20f883e"
        })
    end, nil, {
        timeouts = {6, 10}
    }, 'getBookSourcesPage')
end

function M:getBookSourcesListNew(callback)
    local ret, err_msg = self:_getBookSourcesPage()
    if not (H.is_tbl(ret) and ret.md5) then
        return nil, err_msg and tostring(err_msg) or "未知错误"
    end
    local md5 = ret.md5
    local total_pages = tonumber(ret.page) or 1
    if total_pages < 1 then total_pages = 1 end

    local all_sources = {}
    local errors = {}

    local pages = map_pages(total_pages, function(p)
        return self:handleResponse(function()
            return self.client:getBookSourcesNew({
                md5 = md5,
                page = tostring(p),
            })
        end, nil, {
            timeouts = {8, 18}
        }, 'getBookSourcesList')
    end, 4)

    for p = 1, total_pages do
        local page_data, page_err = pages[p][1], pages[p][2]
        if H.is_tbl(page_data) then
            for _, source in ipairs(page_data) do
                table.insert(all_sources, source)
            end
        else
            table.insert(errors, page_err and tostring(page_err) or string.format("获取第%d页书源失败", p))
        end
    end

    if #errors > 0 then
        return nil, table.concat(errors, "; ")
    end

    local response = {
        isSuccess = true,
        data = all_sources,
    }

    if H.is_func(callback) then
        return callback(response)
    end
    return all_sources
end

function M:refreshBook(chapter, callback)
    if not (H.is_tbl(chapter) and H.is_str(chapter.bookUrl)) then
        return nil, '刷新书籍出错'
    end
    local bookUrl = chapter.bookUrl
    return self:handleResponse(function()
        return self.client:refreshBook({
            bookurl = bookUrl,
        })
    end, callback, {
        timeouts = {10, 20}
    }, 'refreshBook')
end

function M:getBookshelf(callback)
    return self:getBookshelfNew(callback)
end

function M:getChapterList(bookinfo, callback)
    return self:getChapterListNew(bookinfo, callback)
end

function M:getBookContent(chapter, callback)
    return self:getBookContentNew(chapter, callback)
end

function M:saveBook(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and H.is_str(bookinfo.origin) and H.is_str(bookinfo.bookUrl) and
        H.is_str(bookinfo.originName)) then
        return nil, "saveBook参数错误"
    end

    return self:handleResponse(function()
        return self.client:saveBook(buildBookPayload(bookinfo))
    end, callback, {
        timeouts = {10, 12}
    }, 'saveBook')
end

function M:deleteBook(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and H.is_str(bookinfo.origin) and H.is_str(bookinfo.bookUrl)) then
        return nil, "deleteBook参数错误"
    end

    return self:handleResponse(function()
        return self.client:deleteBook(buildBookPayload(bookinfo))
    end, callback, {
        timeouts = {6, 8}
    }, 'deleteBook')
end

function M:getBookSourcesList(callback)
    local summaries, err = self:getBookSourcesListNew()
    if not summaries then return nil, err end
    local json = require("json")
    local batches = {}
    for first = 1, #summaries, 50 do
        local ids, metadata = {}, {}
        for index = first, math.min(first + 49, #summaries) do
            local item = summaries[index]
            if type(item.bookSourceUrl) ~= "string" or item.bookSourceUrl == "" then
                return nil, "书源摘要缺少 URL"
            end
            ids[#ids + 1] = item.bookSourceUrl
            metadata[item.bookSourceUrl] = item
        end
        batches[#batches + 1] = { ids = ids, metadata = metadata }
    end

    local fetched = map_pages(#batches, function(b_idx)
        return self:handleResponse(function()
            return self.client:getBookSourceJson({ spore_payload = batches[b_idx].ids })
        end, nil, { timeouts = {20, 30} }, 'getBookSourceJson')
    end, 4)

    local sources = {}
    for b_idx, spec in ipairs(batches) do
        local ids, metadata = spec.ids, spec.metadata
        local raw, fetch_err = fetched[b_idx][1], fetched[b_idx][2]
        local ok, batch = pcall(json.decode, raw or "")
        if not ok or type(batch) ~= "table" or #batch ~= #ids then
            return nil, fetch_err or "完整书源批量数据异常"
        end
        local by_url = {}
        for _, source in ipairs(batch) do
            if type(source) ~= "table" or not metadata[source.bookSourceUrl]
                    or by_url[source.bookSourceUrl] then
                return nil, "完整书源批量 URL 不匹配"
            end
            by_url[source.bookSourceUrl] = source
        end
        for _, id in ipairs(ids) do
            local source, summary = by_url[id], metadata[id]
            if not source then return nil, "完整书源批量缺项" end
            source.enabled = summary.enabled
            source.enabledExplore = summary.enabledExplore
            source.bookSourceGroup = summary.bookSourceGroup
            sources[#sources + 1] = source
        end
    end
    if H.is_func(callback) then return callback({ isSuccess = true, data = sources }) end
    return sources
end

function M:getBookSourcesExploreUrl(bookSourceUrl, callback)
    if not (H.is_str(bookSourceUrl) and bookSourceUrl ~= "") then
        return nil, "获取书源探索参数错误"
    end
    local ret, err_msg = self:handleResponse(function()
        return self.client:getBookSourcesExploreUrl({
            bookSourceUrl = bookSourceUrl,
            need = nil,
        })
    end, nil, {
        timeouts = {12, 18},
    }, 'getBookSourcesExploreUrl')
    if not (H.is_tbl(ret) and H.is_str(ret.found)) then
        return nil, err_msg and tostring(err_msg) or "源探索未设置"
    end
    local explore_url = {
        exploreUrl = ret.found,
        bookSourceUrl = bookSourceUrl,
    }
    if H.is_func(callback) then
        return callback(explore_url)
    end
    return explore_url
end

function M:getAvailableBookSource2(options, _)
    if not (H.is_tbl(options) and H.is_str(options.book_url)) then
        return nil, '获取可用书源参数错误'
    end
    local bookUrl = options.book_url
    local ret, err_msg = self:handleResponse(function()
        return self.client:urlsaveBook({
            url = bookUrl,
        })
    end, nil, {
        timeouts = {15, 20},
    }, 'getAvailableBookSource')

    if ret == nil then
        return nil, err_msg or "未知错误"
    else
        if H.is_tbl(ret) and not H.is_tbl(ret[1]) then
            return {list = {ret}}
        end
        return {list = ret}
    end
end

function M:getAvailableBookSource(options, on_finish, on_chunk)
    if not (H.is_tbl(options) and H.is_str(options.book_url) and
            H.is_str(options.name) and options.name ~= "") then
        if H.is_func(on_finish) then on_finish(false, '获取可用书源参数错误') end
        return nil
    end
    on_finish = H.is_func(on_finish) and on_finish or function() end
    on_chunk = H.is_func(on_chunk) and on_chunk or function() end

    local book_name = options.name
    local book_author = options.author

    local cancel_func
    local finish_sent = false
    local all_results = {}
    local seen_origin = {}
    local function send_finish(success, data, msg, last_index)
        if finish_sent then return end
        finish_sent = true
        pcall(on_finish, success, data, msg, last_index)
    end

    cancel_func = self:searchBookMulti({
        search_text = book_name,
        name = book_name,
        author = book_author,
    }, function(chunk)
        local new_chunk = {}
        if H.is_tbl(chunk) then
            for _, book in ipairs(chunk) do
                local origin = book.origin
                if H.is_str(origin) and not seen_origin[origin] then
                    seen_origin[origin] = true
                    table.insert(all_results, book)
                    table.insert(new_chunk, book)
                end
            end
        end
        if #new_chunk > 0 then
            pcall(on_chunk, new_chunk)
        end
    end, function(success, msg, server_last_index)
        if success then
            send_finish(true, { list = all_results }, nil, server_last_index)
        else
            send_finish(false, nil, msg or "搜索失败")
        end
    end)

    return cancel_func
end

function M:searchBookSingle(options, callback)
    if not (H.is_tbl(options) and H.is_str(options.search_text) and
            options.search_text ~= '' and H.is_str(options.book_source_url)) then
        return nil, "searchBookSingle参数错误"
    end

    local search_text = options.search_text
    local bookSourceUrl = options.book_source_url

    return self:handleResponse(function()
        return self.client:searchBook({
            key = search_text,
            bookSourceUrl = bookSourceUrl,
            page = 1,
        })
    end, callback, {
        timeouts = {20, 30},
    }, 'searchBookSingle')
end

function M:changeBookSource(new_book_source, callback)
    if not H.is_tbl(new_book_source) or not H.is_str(new_book_source.bookUrl) or not H.is_str(new_book_source.newUrl) or
        not H.is_str(new_book_source.bookSourceUrl) then
        return nil, '更换书源参数错误'
    end

    return self:handleResponse(function()
        return self.client:setBookSource({
            bookUrl = new_book_source.bookUrl,
            bookSourceUrl = new_book_source.bookSourceUrl,
            newUrl = new_book_source.newUrl,
        })
    end, callback, {
        timeouts = {25, 30},
    }, 'changeBookSource')
end

function M:refreshBookContent(chapter, callback)
    if not (H.is_tbl(chapter) and H.is_str(chapter.bookUrl) and H.is_num(chapter.chapters_index)) then
        return nil, '刷新章节出错'
    end
    local bookUrl = chapter.bookUrl
    local chapters_index = chapter.chapters_index
    return self:handleResponse(function()
        return self.client:fetchBookContent({
            url = bookUrl,
            index = chapters_index,
        })
    end, callback, {
        timeouts = {10, 20}
    }, 'refreshBookContent')
end

function M:saveBookProgress(chapter, callback)
    if not (H.is_tbl(chapter) and H.is_str(chapter.title) and H.is_str(chapter.bookUrl) and H.is_num(chapter.chapters_index)) then
        return nil, '参数错误'
    end
    local chapters_index = chapter.chapters_index
    local bookUrl = chapter.bookUrl
    local title = chapter.title
    return self:handleResponse(function()
        return self.client:saveBookProgress({
            index = chapters_index,
            url = bookUrl,
            title = title,
            pos = 0,
        })
    end, callback, {
        timeouts = {3, 5}
    }, 'saveBookProgress')
end

function M:getReplaceRules(callback)
    return self:handleResponse(function()
        return self.client:getReplaceRulesPage({ v = os.time() })
    end, function(page_response)
        if not (type(page_response) == "table" and page_response.isSuccess == true
            and type(page_response.data) == "table") then
            if callback then callback({ type = "ERROR", message = "获取替换规则分页信息失败" }) end
            return nil, "获取替换规则分页信息失败"
        end
        local meta = page_response.data
        local total_pages = tonumber(meta.page)
        if not (total_pages and total_pages >= 0 and total_pages < math.huge
            and total_pages == math.floor(total_pages) and type(meta.md5) == "string") then
            if callback then callback({ type = "ERROR", message = "替换规则分页数据格式异常" }) end
            return nil, "替换规则分页数据格式异常"
        end

        local all_rules = {}
        local errors = {}
        local pages = map_pages(total_pages, function(p)
            return self:handleResponse(function()
                return self.client:getReplaceRulesNew({ md5 = meta.md5, page = tostring(p), v = os.time() })
            end)
        end, 4)

        for p = 1, total_pages do
            local rules_data, rules_err = pages[p][1], pages[p][2]
            local valid, validation_err = TextTransformRules.validateSnapshot(rules_data)
            if valid then
                for _, rule in ipairs(rules_data) do
                    table.insert(all_rules, rule)
                end
            else
                table.insert(errors, tostring(rules_err or validation_err))
            end
        end

        if #errors > 0 then
            if callback then callback({ type = "ERROR", message = "拉取替换规则失败: " .. table.concat(errors, "; ") }) end
            return nil, table.concat(errors, "; ")
        end

        if callback then callback({ type = "SUCCESS", body = all_rules }) end
        return all_rules
    end, { timeouts = {30, 60} }, 'getReplaceRules')
end

function M:getProxyCoverUrl(coverUrl)
    if not H.is_str(coverUrl) or coverUrl == "" then return coverUrl end
    local resolved, is_direct = resolveProxyUrl(self, coverUrl)
    if is_direct then return resolved end
    if coverUrl:match("^%s*[hH][tT][tT][pP][sS]?://") then
        return { resolved, coverUrl }
    end
    return resolved
end

function M:getProxyImageUrl(_, img_src)
    if not H.is_str(img_src) or img_src == "" then return img_src end
    if string.sub(img_src, 1, 11) == "data:image/" then
        return img_src
    end
    if string.sub(img_src, 1, 3) == "dp:" then
        return ""
    end
    local resolved = resolveProxyUrl(self, img_src)
    return resolved
end

function M:_getSearchBookSources()
    if H.is_func(self.source_summary_loader) then
        local ok, sources, err = pcall(self.source_summary_loader)
        if ok then return sources, err end
        return nil, tostring(sources)
    end
    return self:getBookSourcesList()
end

function M:searchBookMulti(options, on_chunk, on_finish)
    if not (H.is_tbl(options) and H.is_str(options.search_text) and options.search_text ~= '') then
        if H.is_func(on_finish) then on_finish(false, "输入参数错误") end
        return nil
    end

    local is_exact_search = false
    local search_text = util.trim(options.search_text)
    if string.sub(search_text, 1, 1) == "=" then
        is_exact_search = true
        search_text = util.trim(string.sub(search_text, 2))
    end
    if search_text == '' then
        if H.is_func(on_finish) then on_finish(false, "输入参数错误") end
        return nil
    end

    local book_sources, err_msg = self:_getSearchBookSources()
    if not (H.is_tbl(book_sources) and H.is_tbl(book_sources[1])) then
        if H.is_func(on_finish) then
            on_finish(false, err_msg or (H.is_tbl(book_sources) and "没有启用的书源" or "获取书源列表失败"))
        end
        return nil
    end

    local url_filter
    if H.is_tbl(options.book_source_urls) and #options.book_source_urls > 0 then
        url_filter = {}
        for _, u in ipairs(options.book_source_urls) do
            if H.is_str(u) and u ~= "" then url_filter[u] = true end
        end
    end
    local active_sources = {}
    for _, source in ipairs(book_sources) do
        if H.is_tbl(source) and source.enabled and H.is_str(source.bookSourceUrl) and
                source.bookSourceUrl ~= "" and (not url_filter or url_filter[source.bookSourceUrl]) then
            table.insert(active_sources, {
                bookSourceUrl = source.bookSourceUrl,
                bookSourceName = source.bookSourceName,
            })
        end
    end
    if #active_sources == 0 then
        if H.is_func(on_finish) then on_finish(false, "没有启用的书源") end
        return nil
    end
    active_sources = bookutil.list_shuffle(active_sources)

    local MAX_SOURCES = 500
    if #active_sources > MAX_SOURCES then
        for i = #active_sources, MAX_SOURCES + 1, -1 do
            active_sources[i] = nil
        end
    end

    local server_settings = {
        server_address = self.settings.server_address,
        reader3_un = self.settings.reader3_un,
        reader3_pwd = self.settings.reader3_pwd,
    }
    local token = self.tokenManager and self.tokenManager:get() or nil
    local filter_opts = {
        name = options.name,
        author = options.author,
    }

    local TaskQueue = require("Legado.task.v2")
    local task = TaskQueue.run(function(ctx)
        local qread_mod = require("Legado.spore.qread")
        local bookutil = require("Legado.spore.bookutil")
        local inst = qread_mod:new({ settings = server_settings })
        if token and inst.tokenManager then
            inst.tokenManager:set(token)
        end

        ctx.map(active_sources, function(src)
            if ctx.is_cancelled() then return end
            local status, ret = pcall(function()
                return inst:handleResponse(function()
                    return inst.client:searchBook({
                        key = search_text,
                        bookSourceUrl = src.bookSourceUrl,
                        page = 1,
                    })
                end, nil, {
                    timeouts = { 10, 15 },
                }, 'searchBookSingle')
            end)

            if status and type(ret) == "table" then
                local chunk = {}
                for _, book in ipairs(ret) do
                    if type(book) == "table" and bookutil.filter_search(book, search_text, is_exact_search, filter_opts)
                            and type(book.name) == "string" and book.name ~= ""
                            and type(book.bookUrl) == "string" and book.bookUrl ~= "" then
                        table.insert(chunk, book)
                    end
                end
                if #chunk > 0 then
                    ctx.emit("chunk", chunk)
                end
            end
        end, 4)

        return true
    end, nil, { channel = "search_stream", engine = "copas", timeout = 120 })

    if H.is_func(on_chunk) then
        task:on("chunk", on_chunk)
    end

    if H.is_func(on_finish) then
        task:on("done", function(ok, res)
            if ok then
                on_finish(true, nil)
            else
                local Error = require("Legado.Helper.Error")
                on_finish(false, Error.extract_message(res))
            end
        end)
    end

    return function()
        if not task:is_done() then
            task:cancel("已取消")
        end
    end
end

function M:exploreBook(options, callback)
    if not (H.is_tbl(options) and H.is_str(options.ruleFindUrl) and H.is_str(options.bookSourceUrl)) then
        return nil, "发现书籍参数错误"
    end

    local page = options.page or 1

    return self:handleResponse(function()
        return self.client:exploreBook({
            ruleFindUrl = options.ruleFindUrl,
            page = page,
            bookSourceUrl = options.bookSourceUrl,
        })
    end, callback, {
        timeouts = {18, 30},
    }, 'exploreBook')
end

return M
