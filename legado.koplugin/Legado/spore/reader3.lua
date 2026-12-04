local util = require("util")
local socket_url = require("socket.url")
local socketutil = require("socketutil")
local H = require("Legado/Helper")
local safe_pcall = require("Legado.Helper.Error").pcall
local BaseSpec = require("Legado.spore.base")
local Probe = require("Legado.Helper.Probe")

local M = BaseSpec:extend{
    name = "reader3",
    uses_local_text_transform = true,
    client = nil,
    settings = nil,
}

function M:init()
    BaseSpec.init(self)
end

local function buildBookPayload(bookinfo)
    return {
        v = os.time(),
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

local function getApiRootUrl(self)
    local server_address = self.settings and self.settings.server_address or ""
    return server_address:gsub("/reader3$", ""), server_address
end

function M:reader3Login()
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
            code = "",
            isLogin = true,
            v = os.time()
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

function M:getBookshelf(callback)
    return self:handleResponse(function()
        return self.client:getBookshelf({
            refresh = 0,
            v = os.time()
        })
    end, callback, {
        timeouts = {8, 12}
    }, 'getBookshelf')
end

function M:saveBook(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and H.is_str(bookinfo.origin) and H.is_str(bookinfo.bookUrl) and
        H.is_str(bookinfo.originName)) then
        return nil, "输入参数错误"
    end

    return self:handleResponse(function()
        return self.client:saveBook(buildBookPayload(bookinfo))
    end, callback, {
        timeouts = {10, 12}
    }, 'saveBook')
end

function M:deleteBook(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.name) and H.is_str(bookinfo.origin) and H.is_str(bookinfo.bookUrl)) then
        return nil, "输入参数错误"
    end

    return self:handleResponse(function()
        return self.client:deleteBook(buildBookPayload(bookinfo))
    end, callback, {
        timeouts = {6, 8}
    }, 'deleteBook')
end

function M:getChapterList(bookinfo, callback)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl)) then
        return nil, "参数错误"
    end

    local params = {
        url = bookinfo.bookUrl,
        refresh = bookinfo.refresh == true and 1 or 0,
    }
    local bookSourceUrl = bookinfo.bookSourceUrl or bookinfo.origin
    if H.is_str(bookSourceUrl) and bookSourceUrl ~= "" then
        params.bookSourceUrl = bookSourceUrl
    end

    return self:handleResponse(function()
        params.v = os.time()
        return self.client:getChapterList(params)
    end, callback, {
        timeouts = {10, 18}
    }, 'getChapterList')
end

local function fetchBookContent(self, chapter, callback, opts)
    if not (H.is_tbl(chapter) and H.is_str(chapter.bookUrl) and H.is_num(chapter.chapters_index)) then
        return nil, opts.err_msg
    end

    local params = {
        url = chapter.bookUrl,
        index = chapter.chapters_index,
    }
    if opts.refresh then
        params.refresh = opts.refresh
    end
    local bookSourceUrl = chapter.bookSourceUrl or chapter.origin
    if H.is_str(bookSourceUrl) and bookSourceUrl ~= "" then
        params.bookSourceUrl = bookSourceUrl
    end

    return self:handleResponse(function()
        params.v = os.time()
        return self.client:getBookContent(params)
    end, callback, {
        timeouts = opts.timeouts
    }, opts.action)
end

function M:getBookContent(chapter, callback)
    return fetchBookContent(self, chapter, callback, {
        err_msg = 'getBookContent参数错误',
        timeouts = {18, 25},
        action = 'getBookContent',
    })
end

function M:refreshBookContent(chapter, callback)
    return fetchBookContent(self, chapter, callback, {
        err_msg = '刷新章节出错',
        refresh = 1,
        timeouts = {10, 20},
        action = 'refreshBookContent',
    })
end

function M:saveBookProgress(chapter, callback)
    if not (H.is_tbl(chapter) and H.is_str(chapter.name) and H.is_str(chapter.bookUrl) and H.is_num(chapter.chapters_index)) then
        return nil, '参数错误'
    end
    local chapters_index = chapter.chapters_index

    return self:handleResponse(function()
        local timestamp = os.time()
        return self.client:saveBookProgress({
            name = chapter.name,
            author = chapter.author or '',
            durChapterPos = 0,
            durChapterIndex = chapters_index,
            durChapterTime = timestamp * 1000,
            durChapterTitle = chapter.title or '',
            index = chapters_index,
            url = chapter.bookUrl,
            v = timestamp,
        })
    end, callback, {
        timeouts = {3, 5}
    }, 'saveBookProgress')
end

local function custom_urlEncode(str)
    if str == nil then
        return ""
    end
    local segment_chars = {
        ['-'] = true,
        ['.'] = true,
        ['_'] = true,
        ['~'] = true,
        [','] = true,
        ['!'] = true,
        ['*'] = true,
        ['\''] = true,
        ['('] = true,
        [')'] = true,
        ['/'] = true,
        ['?'] = true,
        ['&'] = true,
        ['='] = true,
        [':'] = true,
        ['@'] = true
    }

    return string.gsub(str, "([^A-Za-z0-9_])", function(c)
        if segment_chars[c] then
            return c
        else
            return string.format("%%%02X", string.byte(c))
        end
    end)
end

function M:getProxyCoverUrl(coverUrl)
    if not H.is_str(coverUrl) then return coverUrl end
    local api_root_url = getApiRootUrl(self)
    return socket_url.absolute(api_root_url, coverUrl)
end

function M:getProxyImageUrl(_, img_src)
    local res_img_src = H.is_str(img_src) and tostring(img_src) or ""
    if res_img_src:find("^https?://") then return res_img_src end
    local api_root_url = getApiRootUrl(self)
    res_img_src = custom_urlEncode(res_img_src):gsub("^__API_ROOT__", "")
    return socket_url.absolute(api_root_url, res_img_src)
end

function M:getProxyEpubUrl(_, htmlUrl)
    htmlUrl = H.is_str(htmlUrl) and tostring(htmlUrl) or ""
    local api_root_url, server_address = getApiRootUrl(self)
    if server_address:match("/reader3$") and htmlUrl:match("%.x?html$") then
        htmlUrl = custom_urlEncode(htmlUrl)
        return socket_url.absolute(api_root_url, htmlUrl)
    else
        return htmlUrl
    end
end

function M:getBookSourcesList(callback)
    return self:handleResponse(function()
        return self.client:getBookSources({
            simple = 0,
            v = os.time()
        })
    end, callback, {
        timeouts = {20, 30},
    }, 'getBookSourcesList')
end

function M:getReplaceRules(callback)
    return self:handleResponse(function()
        return self.client:getReplaceRules({
            v = os.time()
        })
    end, callback, {
        timeouts = {20, 30},
    }, 'getReplaceRules')
end

function M:getTxtTocRules(callback)
    return self:handleResponse(function()
        return self.client:getTxtTocRules({
            v = os.time()
        })
    end, callback, {
        timeouts = {20, 30},
    }, 'getTxtTocRules')
end

function M:getBookSourcesExploreUrl(bookSourceUrl, callback)
    local ret, err_msg = self:_getBookSource({
        bookSourceUrl = bookSourceUrl,
    })
    if not (H.is_tbl(ret) and H.is_str(ret.exploreUrl)) then
        return nil, err_msg and tostring(err_msg) or "源探索未设置"
    end
    local explore_url = {
        exploreUrl = ret.exploreUrl,
        BookSourceUrl = bookSourceUrl,
    }
    if H.is_func(callback) then
        return callback(explore_url)
    end
    return explore_url
end

function M:_getBookSource(options, callback)
    if not (H.is_tbl(options) and H.is_str(options.bookSourceUrl)) then
        return nil, '获取书源详情参数错误'
    end
    return self:handleResponse(function()
        return self.client:getBookSource({
            bookSourceUrl = options.bookSourceUrl,
            v = os.time()
        })
    end, callback, {
        timeouts = {10, 15},
    }, 'getBookSource')
end

function M:exploreBook(options, callback)
    if not (H.is_tbl(options) and H.is_str(options.ruleFindUrl) and H.is_str(options.bookSourceUrl)) then
        return nil, "书源发现参数错误"
    end

    local page = options.page or 1

    return self:handleResponse(function()
        return self.client:exploreBook({
            ruleFindUrl = options.ruleFindUrl,
            page = page,
            bookSourceUrl = options.bookSourceUrl,
            v = os.time(),
        })
    end, callback, {
        timeouts = {18, 30},
    }, 'exploreBook')
end

local function fetch_sse_stream_sync(req_url, timeout_sec, ctx, on_event_sync)
    local copas = require("Legado.vendor.copas")
    local SSEClientCopas = require("Legado.Helper.SSEClientCopas")

    local max_time = timeout_sec or 120
    local t_start = Probe.start("Spore", "SSE_STREAM", req_url, string.format("(timeout: %ds)", max_time))

    local function probe_fail(reason)
        Probe.fail("Spore", "SSE_STREAM", req_url, t_start, reason)
    end

    local function probe_done()
        Probe.done("Spore", "SSE_STREAM", req_url, t_start, "200 OK", "stream finished")
    end

    local last_status = nil
    local finish_err = nil
    local result = nil
    local ev_queue = {}
    local waiter = coroutine.running()

    local function wake_waiter()
        if waiter then copas.wakeup(waiter) end
    end

    local ok_open, handle = pcall(SSEClientCopas.open, {
        url = req_url,
        timeout = max_time,
        headers = {
            ["Connection"] = "close",
            ["User-Agent"] = "KOReader-Legado",
        },
        on_status = function(code)
            last_status = code
        end,
        on_event = function(evt_name, data_str)
            ev_queue[#ev_queue + 1] = { evt_name, data_str }
            wake_waiter()
        end,
        on_close = function(err)
            finish_err = err
            wake_waiter()
        end,
    })
    if not ok_open then
        probe_fail(tostring(handle))
        return false, tostring(handle)
    end

    local q_head = 1
    local function drain_queue()
        while q_head <= #ev_queue do
            local ev = ev_queue[q_head]
            ev_queue[q_head] = nil
            q_head = q_head + 1
            local res = on_event_sync(ev[1], ev[2])
            if res == true then
                result = true
                return true
            elseif res == "RETRY_LOGIN" then
                result = "RETRY_LOGIN"
                return true
            elseif type(res) == "string" and res ~= "" then
                result = res
                return true
            end
        end
        q_head = 1
        return false
    end

    local cancelled = false
    while not handle:is_done() do
        if ctx and ctx.is_cancelled() then
            cancelled = true
            handle:cancel()
            break
        end
        if drain_queue() then
            handle:cancel()
            break
        end
        if not handle:is_done() and q_head > #ev_queue then
            copas.sleep(0.1)
        end
    end
    if not result and not cancelled then
        drain_queue()
    end
    if cancelled then
        probe_fail("已取消")
        return false, "已取消"
    end

    if result then
        if result == true then
            probe_done()
            return true
        end
        probe_fail(result)
        return false, result
    end

    if last_status == 401 then
        probe_fail("RETRY_LOGIN (401)")
        return false, "RETRY_LOGIN"
    elseif last_status and last_status ~= 200 then
        local msg = "HTTP状态码异常: " .. tostring(last_status)
        probe_fail(msg)
        return false, msg
    end

    if finish_err then
        probe_fail(finish_err)
        return false, finish_err
    end

    probe_done()
    return true
end

function M:_runSSETask(opts)
    local server_address = self.settings.server_address
    local initial_token = self:ensureTokenManager():get()
    local TaskQueue = require("Legado.task.v2")

    local task = TaskQueue.run(function(ctx)
        local token = initial_token
        if (not token or token == "") and self._need_login then
            local ok_lg, new_tok = self:reader3Login()
            if ok_lg and H.is_str(new_tok) then
                token = new_tok
            end
        end

        local function build_req_url(cur_tok)
            local parts = opts.build_query_parts()
            table.insert(parts, "v=" .. tostring(os.time()))
            if H.is_str(cur_tok) and cur_tok ~= "" then
                table.insert(parts, "accessToken=" .. cur_tok)
            end
            local parsed = socket_url.parse(server_address)
            parsed.path = (parsed.path or ""):gsub("/+$", "") .. opts.endpoint
            parsed.query = table.concat(parts, "&")
            return socket_url.build(parsed)
        end

        local server_last_index = nil
        local server_is_end = false
        local JSON = require("json")

        local function do_fetch(cur_tok)
            local req_url = build_req_url(cur_tok)
            return fetch_sse_stream_sync(req_url, opts.stream_timeout or 120, ctx, function(evt_name, data_str)
                if evt_name == "message" then
                    local ok_j, obj = pcall(JSON.decode, data_str)
                    if ok_j and H.is_tbl(obj) then
                        if tonumber(obj.lastIndex) then
                            server_last_index = tonumber(obj.lastIndex)
                        end
                        opts.on_message(obj, ctx)
                    end
                elseif evt_name == "end" then
                    local ok_e, obj_e = pcall(JSON.decode, data_str)
                    if ok_e and H.is_tbl(obj_e) then
                        if tonumber(obj_e.lastIndex) then
                            server_last_index = tonumber(obj_e.lastIndex)
                        end
                        if obj_e.isEnd == true then
                            server_is_end = true
                        end
                    end
                    return true
                elseif evt_name == "error" then
                    local ok_e, obj_e = pcall(JSON.decode, data_str)
                    local msg = ok_e and H.is_tbl(obj_e) and obj_e.errorMsg or data_str
                    if H.is_str(msg) and (msg:find("NEED_LOGIN", 1, true) or msg:find("登录", 1, true)) then
                        return "RETRY_LOGIN"
                    end
                    return msg or opts.default_err or "网络请求失败"
                end
                return false
            end)
        end

        local ok_f, err_f = do_fetch(token)
        if not ok_f and err_f and (err_f:find("401") or err_f == "RETRY_LOGIN") then
            if self._need_login then
                local ok_lg2, new_tok2 = self:reader3Login()
                if ok_lg2 and H.is_str(new_tok2) then
                    ok_f, err_f = do_fetch(new_tok2)
                end
            end
        end

        if not ok_f and err_f ~= "RETRY_LOGIN" and err_f ~= "已取消" then
            error({ message = err_f or opts.default_err or "网络请求失败" })
        end

        return opts.build_result(server_is_end, server_last_index)
    end, nil, { channel = "search_stream", engine = "copas", timeout = opts.task_timeout or 125 })

    if H.is_func(opts.on_chunk) then
        task:on("chunk", opts.on_chunk)
    end
    if H.is_func(opts.on_done) then
        task:on("done", opts.on_done)
    end

    return function()
        if not task:is_done() then
            task:cancel("已取消")
        end
    end
end

function M:getAvailableBookSource(options, on_finish, on_chunk)
    if not (H.is_tbl(options) and H.is_str(options.book_url) and options.book_url ~= "") then
        if H.is_func(on_finish) then on_finish(false, nil, '获取可用书源参数错误') end
        return function() end
    end

    local book_url = options.book_url
    local last_index = (H.is_num(options.last_index) and options.last_index >= 0) and options.last_index or -1
    local all_results = {}
    local seen_origin = {}

    return self:_runSSETask({
        endpoint = "/searchBookSourceSSE",
        default_err = "换源搜索失败",
        build_query_parts = function()
            return {
                "url=" .. util.urlEncode(book_url),
                "lastIndex=" .. tostring(last_index),
                "searchSize=30",
                "bookSourceGroup=",
                "refresh=0",
                "concurrentCount=32",
            }
        end,
        on_message = function(obj, ctx)
            local chunk = {}
            if H.is_tbl(obj.data) then
                for _, book in ipairs(obj.data) do
                    if H.is_tbl(book) and H.is_str(book.origin) and not seen_origin[book.origin] then
                        seen_origin[book.origin] = true
                        table.insert(all_results, book)
                        table.insert(chunk, book)
                    end
                end
            end
            if #chunk > 0 then
                ctx.emit("chunk", chunk)
            end
        end,
        build_result = function(server_is_end, server_last_index)
            return {
                list = all_results,
                lastIndex = server_is_end and nil or server_last_index,
                isEnd = server_is_end,
            }
        end,
        on_chunk = on_chunk,
        on_done = H.is_func(on_finish) and function(ok, res)
            if ok then
                local res_list = (type(res) == "table" and res.list) or {}
                local last_idx = (type(res) == "table" and res.lastIndex) or nil
                on_finish(true, { list = res_list }, nil, last_idx)
            else
                local Error = require("Legado.Helper.Error")
                on_finish(false, nil, Error.extract_message(res))
            end
        end or nil,
    })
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
            v = os.time()
        })
    end, callback, {
        timeouts = {25, 30},
    }, 'changeBookSource')
end

function M:searchBookSingle(options, callback)
    if not (H.is_tbl(options) and H.is_str(options.search_text) and
            options.search_text ~= '' and H.is_str(options.book_source_url)) then
        return nil, "输入参数错误"
    end

    local search_text = options.search_text
    local bookSourceUrl = options.book_source_url
    local concurrentCount = options.concurrent_count or 32

    return self:handleResponse(function()
        return self.client:searchBook({
            key = search_text,
            bookSourceGroup = '',
            concurrentCount = concurrentCount,
            bookSourceUrl = bookSourceUrl,
            lastIndex = -1,
            page = 1,
            v = os.time()
        })
    end, callback, {
        timeouts = {20, 30},
    }, 'searchBookSingle')
end

function M:searchBookMulti(options, on_chunk, on_finish)
    local raw_text = (H.is_tbl(options) and (options.search_text or options.key)) or ""
    if not (H.is_str(raw_text) and raw_text ~= '') then
        if H.is_func(on_finish) then on_finish(false, "输入参数错误") end
        return function() end
    end

    local is_exact_search = false
    local search_text = util.trim(raw_text)
    if string.sub(search_text, 1, 1) == "=" then
        is_exact_search = true
        search_text = util.trim(string.sub(search_text, 2))
    end
    if search_text == '' then
        if H.is_func(on_finish) then on_finish(false, "输入参数错误") end
        return function() end
    end

    local filter_opts = {
        name = options.name,
        author = options.author,
    }
    local bookutil = require("Legado.spore.bookutil")

    if H.is_tbl(options.book_source_urls) and #options.book_source_urls > 0 then
        local urls = {}
        for _, u in ipairs(options.book_source_urls) do
            if H.is_str(u) and u ~= "" then urls[#urls + 1] = u end
        end
        if #urls == 0 then
            if H.is_func(on_finish) then on_finish(false, "没有启用的书源") end
            return function() end
        end
        local TaskQueue = require("Legado.task.v2")
        local Error = require("Legado.Helper.Error")
        local seen_url = {}
        local fail_count, first_err = 0, nil
        local finished = false
        local function finish(success, message)
            if finished then return end
            finished = true
            if H.is_func(on_finish) then on_finish(success, message) end
        end
        local batch = TaskQueue.batch(urls, function(url, _, ctx)
            ctx.throw_if_cancelled()
            local data, err = self:searchBookSingle({ search_text = search_text, book_source_url = url })
            if not data then error(err or "搜索失败") end
            return data
        end, {
            engine = "copas",
            concurrency = 4,
            timeout = 120,
            on_item = function(_, ok, data)
                if finished then return end
                if not ok then
                    fail_count = fail_count + 1
                    first_err = first_err or data
                    return
                end
                if not (H.is_tbl(data) and H.is_func(on_chunk)) then return end
                local chunk = {}
                for _, book in ipairs(data) do
                    if H.is_tbl(book)
                            and H.is_str(book.name) and book.name ~= ""
                            and H.is_str(book.bookUrl) and book.bookUrl ~= ""
                            and not seen_url[book.bookUrl]
                            and bookutil.filter_search(book, search_text, is_exact_search, filter_opts) then
                        seen_url[book.bookUrl] = true
                        chunk[#chunk + 1] = book
                    end
                end
                if #chunk > 0 then on_chunk(chunk) end
            end,
            on_finish = function(_, res)
                if not H.is_tbl(res) then
                    return finish(false, Error.extract_message(res))
                end
                if fail_count == #urls then
                    return finish(false, Error.extract_message(first_err) or "搜索失败")
                end
                finish(true, "没有更多了")
            end,
        })
        return function()
            if batch then batch:cancel() end
            finish(false, "已取消")
        end
    end

    local last_index = (H.is_num(options.last_index) and options.last_index >= 0) and options.last_index or -1
    local is_more_call = last_index >= 0

    if not is_more_call then
        self._search_dedup = {}
    end
    local dedup = self._search_dedup or {}
    self._search_dedup = dedup

    return self:_runSSETask({
        endpoint = "/searchBookMultiSSE",
        default_err = "搜索失败",
        build_query_parts = function()
            return {
                "key=" .. util.urlEncode(search_text),
                "bookSourceGroup=",
                "lastIndex=" .. tostring(last_index),
                "searchSize=50",
                "concurrentCount=32",
            }
        end,
        on_message = function(obj, ctx)
            local chunk = {}
            if H.is_tbl(obj.data) then
                for _, book in ipairs(obj.data) do
                    if H.is_tbl(book)
                            and bookutil.filter_search(book, search_text, is_exact_search, filter_opts)
                            and H.is_str(book.name) and book.name ~= ""
                            and H.is_str(book.bookUrl) and book.bookUrl ~= "" then
                        table.insert(chunk, book)
                    end
                end
            end
            if #chunk > 0 then
                ctx.emit("chunk", chunk)
            end
        end,
        build_result = function(server_is_end, server_last_index)
            return {
                lastIndex = server_is_end and nil or server_last_index,
                isEnd = server_is_end,
            }
        end,
        on_chunk = H.is_func(on_chunk) and function(chunk)
            local filtered_chunk = {}
            for _, b in ipairs(chunk) do
                if not dedup[b.bookUrl] then
                    dedup[b.bookUrl] = true
                    table.insert(filtered_chunk, b)
                end
            end
            if #filtered_chunk > 0 then
                on_chunk(filtered_chunk)
            end
        end or nil,
        on_done = H.is_func(on_finish) and function(ok, res)
            if ok then
                local last_idx = (type(res) == "table" and res.lastIndex) or nil
                on_finish(true, nil, last_idx)
            else
                local Error = require("Legado.Helper.Error")
                on_finish(false, Error.extract_message(res))
            end
        end or nil,
    })
end

M._parsers = require("Legado.Helper.SSEClientCopas")._parsers

return M
