
local socket = require("socket")
local logger = require("logger")
local UIManager = require("ui/uimanager")
local TaskQueue = require("Legado.task.v2")
local Probe = require("Legado.Helper.Probe")

local M = {}

local CHANNEL_NAME = "local_worker"
local SESSION_KEY = "local_interactive"
local DEFAULT_IDLE_TIMEOUT = 120
local DEFAULT_REQ_TIMEOUT = 60
local MAX_CRASH_STREAK = 2

local session = nil
local inflight = nil
local queue = {}
local req_seq = 0
local crash_streak = 0

local function get_current_pid()
    local ok, pid = pcall(function()
        local ffi = require("ffi")
        pcall(ffi.cdef, "int getpid(void);")
        return tonumber(ffi.C.getpid())
    end)
    return ok and pid or 0
end

local function close_parent_db()
    local Backend = package.loaded["Legado/Backend"] or package.loaded["Legado.Backend"]
    if Backend and type(Backend.closeDbManager) == "function" then
        pcall(Backend.closeDbManager, Backend)
    end
end

local function disarm_timer(req)
    if req and req.timer then
        if UIManager and UIManager.unschedule then
            pcall(UIManager.unschedule, UIManager, req.timer)
        end
        req.timer = nil
    end
end

local function notify_callbacks(req, ok, value)
    if not req or not req.callbacks then return end
    local cbs = req.callbacks
    req.callbacks = {}
    for _, cb in ipairs(cbs) do
        if type(cb) == "function" then
            local call_ok, err = pcall(cb, ok, value)
            if not call_ok then
                logger.err("[LocalWorkerSession] callback error:", tostring(err))
            end
        end
    end
end

local unpack_fn = table.unpack or unpack

local ALLOWED_METHODS = {
    downloadChapter = true,
    refreshAndDownloadChapter = true,
    pGetChapterContent = true,
    refreshChaptersCache = true,
    getBookSourcesExploreUrl = true,
    exploreBook = true,
    searchBookSingle = true,
    getChaptersList = true,
    getBookInfo = true,
    addBookToLibrary = true,
    changeBookSource = true,
    getChapterImgListResult = true,
    fetchChapterReview = true,
}

local function encode_positional_args(args, n)
    if type(args) ~= "table" then return {}, 0 end
    local count = tonumber(n) or #args
    local encoded = {}
    for i = 1, count do
        if args[i] ~= nil then
            encoded[tostring(i)] = args[i]
        end
    end
    return encoded, count
end

local function decode_positional_args(args, n)
    local count = tonumber(n) or 0
    if type(args) ~= "table" or count <= 0 then return {}, 0 end
    local out = {}
    for i = 1, count do
        local v = args[tostring(i)]
        if v == nil then v = args[i] end
        out[i] = v
    end
    return out, count
end

local function execute_method_in_child(method, args, n)
    if method == "ping" then
        local echo = type(args) == "table" and (args["1"] or args[1] or args.echo) or nil
        return { pid = get_current_pid(), echo = echo }
    end
    if not ALLOWED_METHODS[method] then
        error("unsupported_local_worker_method: " .. tostring(method))
    end
    local Backend = require("Legado/Backend")
    local fn = Backend[method]
    if type(fn) ~= "function" then
        error("missing_backend_method: " .. tostring(method))
    end
    local params, count = decode_positional_args(args, n)
    return fn(Backend, unpack_fn(params, 1, count))
end

local function run_worker_loop(ctx, idle_timeout)
    local pid = get_current_pid()
    local ttl = tonumber(idle_timeout) or DEFAULT_IDLE_TIMEOUT
    local served = 0

    pcall(function()
        local LocalExtension = require("Legado/LocalExtension")
        if LocalExtension and type(LocalExtension.available) == "function" then
            LocalExtension.available()
        end
    end)

    ctx.emit("ready", { pid = pid })

    local last_active = socket.gettime()
    while not ctx.is_cancelled() do
        local cmd = ctx.receive(1.0)
        if cmd == nil then
            if ttl > 0 and (socket.gettime() - last_active) >= ttl then
                return { reason = "idle", pid = pid, served = served }
            end
        elseif type(cmd) == "table" then
            local action = cmd.action
            local payload = type(cmd.data) == "table" and cmd.data or cmd
            if action == "shutdown" then
                return { reason = payload.reason or "shutdown", pid = pid, served = served }
            elseif action == "exec" then
                last_active = socket.gettime()
                local ok, res = xpcall(function()
                    return execute_method_in_child(payload.op, payload.args, payload.n)
                end, function(err)
                    return tostring(err)
                end)

                local Backend = package.loaded["Legado/Backend"] or package.loaded["Legado.Backend"]
                if Backend and type(Backend.closeDbManager) == "function" then
                    pcall(Backend.closeDbManager, Backend)
                end

                served = served + 1
                last_active = socket.gettime()
                ctx.emit("reply", {
                    req_id = payload.req_id,
                    ok = ok,
                    data = ok and res or nil,
                    err = (not ok) and tostring(res) or nil,
                })
            end
        end
    end

    return { reason = "cancelled", pid = pid, served = served }
end

local dispatch_next

local function hard_kill_session(reason)
    if not session then return end
    local active = session
    active.shutting_down = true
    active.shutdown_reason = active.shutdown_reason or reason or "cancelled"
    if active.task and not active.task:is_done() then
        active.task:cancel(active.shutdown_reason)
    end
end

local function ensure_session(startup_req)
    if session and session.task and not session.task:is_done() then
        return session
    end

    close_parent_db()

    local ttl = tonumber(startup_req.idle_timeout) or DEFAULT_IDLE_TIMEOUT
    TaskQueue.channel(CHANNEL_NAME, {
        max_workers = 1,
        managed = true,
        on_stop = function()
            M.shutdown("user_stopped")
        end,
    })

    local sess = {
        task = nil,
        state = "starting",
        pid = nil,
        started_at = socket.gettime(),
        last_active_at = socket.gettime(),
        served_count = 0,
        idle_timeout = ttl,
        shutting_down = false,
        shutdown_reason = nil,
    }
    session = sess

    local worker_fn = M._worker_loop_override or run_worker_loop
    local task = TaskQueue.session(function(ctx)
        return worker_fn(ctx, ttl)
    end, {
        channel = CHANNEL_NAME,
        key = SESSION_KEY,
        reentrancy = "replace",
    })
    sess.task = task

    task:on("ready", function(data)
        if session ~= sess or sess.shutting_down then return end
        disarm_timer(sess)
        sess.state = "ready"
        sess.pid = type(data) == "table" and data.pid or nil
        sess.last_active_at = socket.gettime()
        local cold_ms = math.floor((sess.last_active_at - sess.started_at) * 1000 + 0.5)
        Probe.eventf("LocalWorker", "SPAWN", nil,
            "pid=%s idle_ttl=%ds cold_ms=%d", tostring(sess.pid or "?"), math.floor(ttl), cold_ms)
        dispatch_next()
    end)

    task:on("reply", function(data)
        if session ~= sess then return end
        if not inflight or type(data) ~= "table" or data.req_id ~= inflight.req_id then return end
        local req = inflight
        if req.cancelled or sess.shutting_down then return end
        inflight = nil
        disarm_timer(req)

        crash_streak = 0
        sess.served_count = sess.served_count + 1
        sess.last_active_at = socket.gettime()

        local cost_ms = math.floor((sess.last_active_at - (req.dispatched_at or sess.last_active_at)) * 1000 + 0.5)
        Probe.eventf("LocalWorker", "EXEC", nil,
            "req=#%d op=%s hit=%s cost_ms=%d ok=%s",
            req.req_id, tostring(req.op), tostring(req.hit or "warm"), cost_ms, tostring(data.ok == true))

        if data.ok then
            notify_callbacks(req, true, data.data)
        else
            notify_callbacks(req, false, data.err or "local_worker_exec_error")
        end

        dispatch_next()
    end)

    task:on("done", function(ok, result)
        if session ~= sess then return end
        disarm_timer(sess)
        session = nil

        local reason = sess.shutdown_reason
        if not reason then
            if ok and type(result) == "table" and result.reason then
                reason = tostring(result.reason)
            elseif ok then
                reason = "completed"
            else
                reason = tostring(result or "crashed")
            end
        end

        local alive_s = math.max(0, socket.gettime() - sess.started_at)
        Probe.eventf("LocalWorker", "EXIT", nil,
            "pid=%s reason=%s reqs=%d alive_s=%.1f",
            tostring(sess.pid or "?"), tostring(reason), sess.served_count, alive_s)

        if inflight then
            local req = inflight
            inflight = nil
            disarm_timer(req)

            local expected = sess.shutting_down or req.cancelled
            if not expected then
                crash_streak = crash_streak + 1
            end
            notify_callbacks(req, false, req.cancel_reason or reason)
        elseif not ok and not sess.shutting_down then
            crash_streak = crash_streak + 1
        end

        if #queue > 0 then
            if crash_streak >= MAX_CRASH_STREAK then
                local pending = queue
                queue = {}
                crash_streak = 0
                for _, req in ipairs(pending) do
                    notify_callbacks(req, false, "local_worker_crash_limit")
                end
            else
                dispatch_next()
            end
        end
    end)

    if session == sess and sess.state == "starting" and not sess.shutting_down then
        local startup_timeout = tonumber(startup_req.req_timeout) or DEFAULT_REQ_TIMEOUT
        if startup_timeout <= 0 then startup_timeout = DEFAULT_REQ_TIMEOUT end
        sess.timer = function()
            if session ~= sess or sess.state ~= "starting" or sess.shutting_down then return end
            sess.timer = nil
            local timed_out = queue[1] == startup_req and table.remove(queue, 1)
            hard_kill_session("local_worker_startup_timeout")
            if timed_out then notify_callbacks(timed_out, false, "local_worker_startup_timeout") end
        end
        UIManager:scheduleIn(math.min(startup_timeout, DEFAULT_REQ_TIMEOUT), sess.timer)
    end

    return sess
end

dispatch_next = function()
    if inflight ~= nil or #queue == 0 then return end
    if not session or not session.task or session.task:is_done() then
        queue[1].triggered_cold = true
        ensure_session(queue[1])
        return
    end
    if session.state ~= "ready" or session.shutting_down then return end

    local req = table.remove(queue, 1)
    req.dispatched_at = socket.gettime()
    req.hit = (session.served_count == 0 and req.triggered_cold) and "cold" or "warm"
    inflight = req

    local req_timeout = tonumber(req.req_timeout) or DEFAULT_REQ_TIMEOUT
    if req_timeout > 0 and UIManager and UIManager.scheduleIn then
        req.timer = function()
            if inflight ~= req then return end
            req.timer = nil
            req.cancelled = true
            req.cancel_reason = "local_worker_timeout"
            hard_kill_session("timeout")
        end
        UIManager:scheduleIn(req_timeout, req.timer)
    end

    local sent, send_err = session.task:send("exec", {
        req_id = req.req_id,
        op = req.op,
        args = req.args,
        n = req.n,
    })
    if not sent then
        disarm_timer(req)
        inflight = nil
        req.cancelled = true
        req.cancel_reason = tostring(send_err or "send_failed")
        notify_callbacks(req, false, req.cancel_reason)
        hard_kill_session("send_failed")
    end
end

local function find_by_key(key)
    if type(key) ~= "string" or key == "" then return nil, nil end
    if inflight and not inflight.cancelled and inflight.key == key then
        return inflight, "inflight"
    end
    for idx, item in ipairs(queue) do
        if item.key == key then
            return item, idx
        end
    end
    return nil, nil
end

local function make_handle(req, cb)
    local handle = { req_id = req.req_id }
    local done = false
    function handle.cancel(self_or_reason, maybe_reason)
        if done then return false end
        done = true
        local reason = (self_or_reason == handle) and maybe_reason or self_or_reason
        reason = reason or "cancelled"

        local removed = false
        for i = #req.callbacks, 1, -1 do
            if req.callbacks[i] == cb then
                table.remove(req.callbacks, i)
                removed = true
                break
            end
        end
        if removed and type(cb) == "function" then
            pcall(cb, false, reason)
        end

        if #req.callbacks > 0 then
            return true
        end

        for i = #queue, 1, -1 do
            if queue[i] == req then
                table.remove(queue, i)
                return true
            end
        end

        if inflight == req then
            req.cancelled = true
            req.cancel_reason = reason
            disarm_timer(req)
            hard_kill_session(reason)
            return true
        end
        return false
    end
    return handle
end

function M.call(op, args, on_done, opts)
    opts = type(opts) == "table" and opts or {}
    local key = (type(opts.key) == "string" and opts.key ~= "") and opts.key or nil
    local reentrancy = opts.reentrancy or "join"

    if key then
        local existing, loc = find_by_key(key)
        if existing then
            if reentrancy == "replace" then
                Probe.eventf("LocalWorker", "REUSE", nil, "key=%s mode=replace", key)
                if loc == "inflight" then
                    existing.cancelled = true
                    existing.cancel_reason = "superseded"
                    disarm_timer(existing)
                    hard_kill_session("superseded")
                elseif type(loc) == "number" then
                    table.remove(queue, loc)
                    notify_callbacks(existing, false, "superseded")
                end
            else
                Probe.eventf("LocalWorker", "REUSE", nil, "key=%s mode=join", key)
                if type(on_done) == "function" then
                    existing.callbacks[#existing.callbacks + 1] = on_done
                end
                return make_handle(existing, on_done)
            end
        end
    end

    local encoded_args, arg_count
    if opts.n ~= nil then
        encoded_args, arg_count = encode_positional_args(args, opts.n)
    elseif type(args) == "table" and (#args > 0 or args[1] ~= nil) then
        encoded_args, arg_count = encode_positional_args(args, #args)
    else
        encoded_args, arg_count = args, 0
    end

    req_seq = req_seq + 1
    local req = {
        req_id = req_seq,
        op = op,
        args = encoded_args,
        n = arg_count,
        key = key,
        req_timeout = opts.req_timeout or DEFAULT_REQ_TIMEOUT,
        idle_timeout = opts.idle_timeout or DEFAULT_IDLE_TIMEOUT,
        callbacks = type(on_done) == "function" and { on_done } or {},
        cancelled = false,
        cancel_reason = nil,
        triggered_cold = false,
    }
    queue[#queue + 1] = req
    dispatch_next()
    return make_handle(req, on_done)
end

function M.shutdown(reason)
    reason = reason or "shutdown"

    if #queue > 0 then
        local pending = queue
        queue = {}
        for _, req in ipairs(pending) do
            notify_callbacks(req, false, reason)
        end
    end

    if not session then return false end

    local active = session
    disarm_timer(active)
    active.shutting_down = true
    active.shutdown_reason = reason

    if inflight then
        local req = inflight
        req.cancelled = true
        req.cancel_reason = reason
        disarm_timer(req)
        if active.task and not active.task:is_done() then
            active.task:cancel(reason)
        end
        return true
    end

    if active.task and not active.task:is_done() then
        if active.state == "ready" then
            local sent = active.task:send("shutdown", { reason = reason })
            if not sent then
                active.task:cancel(reason)
            end
        else
            active.task:cancel(reason)
        end
    end
    return true
end

function M.status()
    return {
        state = session and session.state or "stopped",
        pid = session and session.pid or nil,
        inflight_req_id = inflight and inflight.req_id or nil,
        queued_count = #queue,
        served_count = session and session.served_count or 0,
        last_active_at = session and session.last_active_at or nil,
    }
end

function M._resetForTests()
    M.shutdown("test_reset")
    session = nil
    inflight = nil
    queue = {}
    req_seq = 0
    crash_streak = 0
    M._worker_loop_override = nil
end

function M.isAllowedMethod(method)
    return ALLOWED_METHODS[method] == true
end

M.CHANNEL_NAME = CHANNEL_NAME
M.DEFAULT_IDLE_TIMEOUT = DEFAULT_IDLE_TIMEOUT
M.DEFAULT_REQ_TIMEOUT = DEFAULT_REQ_TIMEOUT

return M
