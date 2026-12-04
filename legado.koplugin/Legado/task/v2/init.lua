local socket = require("socket")
local logger = require("logger")
local TaskModule = require("Legado.task.v2.Task")
local Task = TaskModule.Task
local Engines = require("Legado.task.v2.Engine")
local Batch = require("Legado.task.v2.Batch")

local TaskQueue = {}
TaskQueue.__index = TaskQueue

local Channel = {}
Channel.__index = Channel
local channels = {}

local function norm_key(k)
    return (type(k) == "string" and k ~= "") and k or nil
end

function Channel:new(name, opts)
    opts = opts or {}
    local obj = setmetatable({}, self)
    obj.name = name or "default"
    obj.max_workers = math.max(1, tonumber(opts.max_workers) or 4)
    obj.active_workers = 0
    obj.paused = opts.start_paused == true
    obj.queue = {}
    obj.tasks = {}
    obj.keyed_tasks = {}
    local retry = opts.retry
    local retry_opts = type(retry) == "table" and retry or nil
    obj.retry = {
        max = tonumber(retry_opts and retry_opts.max or retry) or 0,
        delay = tonumber(retry_opts and retry_opts.delay) or 1.0,
        backoff = tonumber(retry_opts and retry_opts.backoff) or 1.5,
    }
    obj.rate_limit_delay = opts.delay or 0
    obj.last_dispatch_time = 0
    obj.timers = {}
    obj.shutting_down = false
    obj.shutdown_reason = nil
    obj._anonymous = false
    obj.managed = opts.managed == true
    obj.on_stop = type(opts.on_stop) == "function" and opts.on_stop or nil
    return obj
end

function Channel:getTask(key)
    key = norm_key(key)
    if not key then return nil end
    local existing = self.keyed_tasks[key]
    if existing and not existing:is_done() and existing.state ~= Task.STATE.CANCELLING then
        return existing
    end
    return nil
end

function Channel:submit(job, opts)
    opts = opts or {}
    opts.channel = self.name
    opts.retry = opts.retry or self.retry

    local key = norm_key(opts.key)
    opts.key = key
    if key then
        local existing = self:getTask(key)
        if existing then
            if opts.reentrancy == "replace" then
                self.keyed_tasks[key] = nil
                existing:cancel(opts.replace_reason or "superseded")
            else
                return existing, true
            end
        end
    end

    local task = Task:new(job, opts)
    self.tasks[task.id] = task
    if key then
        self.keyed_tasks[key] = task
    end

    local function release_slot()
        if task._slot_owned and not task._slot_released then
            task._slot_released = true
            self.active_workers = self.active_workers - 1
            assert(self.active_workers >= 0, "TaskQueue worker slot underflow")
        end
    end

    task:on("attempt_error", function(err, attempt)
        release_slot()
        local delay = task.retry.delay * (task.retry.backoff ^ (attempt - 1))
        task:emit("retry", attempt, task.retry.max, delay, err)
        task.state = Task.STATE.PENDING
        task._slot_owned = false
        task._slot_released = false
        local enqueue = function()
            if not task:is_done() then self:enqueue(task) end
        end
        if delay > 0 then
            self:_schedule_in(delay, enqueue)
        else
            enqueue()
        end
    end)

    task:on("done", function(_, _)
        release_slot()
        self.tasks[task.id] = nil
        if key and self.keyed_tasks[key] == task then
            self.keyed_tasks[key] = nil
        end
        task.job = nil
        task.engine_handle = nil
        task.listeners = {}
        self:schedule()
        self:_maybe_collect()
    end)

    task:on("error", function(err)
        task:emit("final_error", err)
    end)

    self:enqueue(task)
    return task, false
end

function Channel:_schedule_in(delay, callback)
    local UIManager = require("ui/uimanager")
    if not UIManager or not UIManager.scheduleIn then
        callback()
        return nil
    end
    local timer
    timer = function()
        self.timers[timer] = nil
        if not self.shutting_down then callback() end
    end
    self.timers[timer] = true
    UIManager:scheduleIn(delay, timer)
    return timer
end

function Channel:_cancel_timers()
    local UIManager = require("ui/uimanager")
    if UIManager and UIManager.unschedule then
        for timer in pairs(self.timers) do
            pcall(UIManager.unschedule, UIManager, timer)
        end
    end
    self.timers = {}
end

function Channel:_maybe_collect()
    if next(self.tasks) ~= nil then return end
    if self._anonymous and self.active_workers == 0 and #self.queue == 0 and not self.shutting_down then
        channels[self.name] = nil
    elseif self.shutting_down and self.active_workers == 0 and #self.queue == 0 then
        channels[self.name] = nil
    end
end

function Channel:prioritize(task)
    if not task or not task:is_pending() then return false end
    for i, t in ipairs(self.queue) do
        if t == task then
            if i > 1 then
                table.remove(self.queue, i)
                table.insert(self.queue, 1, task)
            end
            return true
        end
    end
    return false
end

function Channel:enqueue(task)
    if self.shutting_down then
        task:cancel(self.shutdown_reason or "channel_shutdown")
        return
    end
    local inserted = false
    for i, t in ipairs(self.queue) do
        local priority, queued_priority = task.priority or 0, t.priority or 0
        if priority > queued_priority or (priority == queued_priority
                and (task.queue_order or 0) > (t.queue_order or 0)) then
            table.insert(self.queue, i, task)
            inserted = true
            break
        end
    end
    if not inserted then
        table.insert(self.queue, task)
    end
    self:schedule()
end

function Channel:schedule()
    if self.paused then return end
    while self.active_workers < self.max_workers and #self.queue > 0 do
        local now = socket.gettime()
        if self.rate_limit_delay > 0 and (now - self.last_dispatch_time) < self.rate_limit_delay then
            local remain = self.rate_limit_delay - (now - self.last_dispatch_time)
            self:_schedule_in(remain, function() self:schedule() end)
            break
        end

        local task = table.remove(self.queue, 1)
        if task and not task:is_done() then
            self.active_workers = self.active_workers + 1
            task._slot_owned = true
            task._slot_released = false
            self.last_dispatch_time = socket.gettime()
            local engine, engine_err = Engines.get(task.engine)
            local ok_start, handle = false, nil
            if engine then ok_start, handle = pcall(engine.start, task) end
            if not ok_start or not handle then
                task:fail(engine_err or (not ok_start and handle) or "engine_start_failed")
                if not task:is_done() and task.state ~= Task.STATE.PENDING then
                    task:transition(Task.STATE.FAILED, nil, "engine_start_failed")
                end
            end
        end
    end
end

function Channel:pause(reason)
    self.paused = true
    self.pause_reason = reason
    for _, task in pairs(self.tasks) do
        if task:is_running() then task:pause() end
    end
end

function Channel:resume()
    self.paused = false
    self.pause_reason = nil
    for _, task in pairs(self.tasks) do
        if task:is_running() then task:resume() end
    end
    self:schedule()
end

function Channel:clearPending(reason)
    local tasks_to_cancel = {}
    for _, task in pairs(self.tasks) do
        if task.state == Task.STATE.PENDING then tasks_to_cancel[#tasks_to_cancel + 1] = task end
    end
    self.queue = {}
    for _, task in ipairs(tasks_to_cancel) do
        task:cancel(reason or "channel_cleared")
    end
    self:_maybe_collect()
end

function Channel:clear()
    return self:clearPending("channel_cleared")
end

function Channel:shutdown(reason)
    if self.shutting_down then return self.active_workers == 0 end
    self.shutting_down = true
    self.shutdown_reason = reason or "channel_shutdown"
    self:_cancel_timers()
    self:clearPending(self.shutdown_reason)
    for _, task in pairs(self.tasks) do
        if not task:is_done() then task:cancel(self.shutdown_reason) end
    end
    self:_maybe_collect()
    return self.active_workers == 0
end

function Channel:forceShutdown(reason)
    return self:shutdown(reason or "channel_force_shutdown")
end

function Channel:hasTasks()
    local queued, active = #self.queue, self.active_workers
    return (queued > 0 or active > 0 or next(self.tasks) ~= nil), queued, active
end

function Channel:get_status()
    local now = socket.gettime()
    local running = {}
    for _, task in pairs(self.tasks) do
        if task:is_running() then
            running[#running + 1] = {
                id = task.id,
                key = task.key,
                engine = task.engine,
                pid = task.engine_handle and task.engine_handle.pid or nil,
                elapsed = task.started_at and math.max(0, now - task.started_at) or 0,
                retry = (task.retry and task.retry.current) or 0,
                progress_ratio = task.progress_ratio,
                progress_msg = task.progress_msg,
            }
        end
    end
    return {
        name = self.name,
        active_workers = self.active_workers,
        max_workers = self.max_workers,
        queued_tasks = #self.queue,
        paused = self.paused,
        is_paused = self.paused,
        pause_reason = self.pause_reason,
        batch_done = self._batch_done,
        batch_total = self._batch_total,
        managed = self.managed == true,
        running = running,
    }
end

function TaskQueue.getChannel(name)
    return name and channels[name] or nil
end

function TaskQueue.channel(name, opts)
    name = name or "default"
    if not channels[name] then
        channels[name] = Channel:new(name, opts)
    end
    return channels[name]
end

function TaskQueue.submit(job, opts)
    opts = opts or {}
    local ch_name = opts.channel or "default"
    local ch = TaskQueue.channel(ch_name, opts)
    return ch:submit(job, opts)
end

function TaskQueue.find(key, channel_name)
    key = norm_key(key)
    if not key then return nil end
    if channel_name then
        local ch = channels[channel_name]
        return ch and ch:getTask(key) or nil
    end
    for _, ch in pairs(channels) do
        local task = ch:getTask(key)
        if task then return task end
    end
    return nil
end

function TaskQueue.prioritize(task)
    local ch = task and task.channel and channels[task.channel]
    return ch and ch:prioritize(task) or false
end

function TaskQueue.spawn(job, opts)
    opts = opts or {}
    opts.engine = "process"
    local has_key = norm_key(opts.key) ~= nil
    local anonymous = not opts.channel and not has_key
    local ch_name = opts.channel
        or (has_key and "spawn_keyed")
        or ("spawn_" .. string.format("%d_%d", math.floor(socket.gettime() * 1000), math.random(1000, 9999)))
    local ch = TaskQueue.channel(ch_name, { max_workers = has_key and not opts.channel and 4 or 1 })
    if anonymous then ch._anonymous = true end
    return ch:submit(job, opts)
end

function TaskQueue.run(job, callback, opts)
    opts = opts or {}
    local task, joined = TaskQueue.submit(job, opts)
    if type(callback) == "function" then
        task:on("done", function(ok, value) callback(ok, value) end)
    end
    return task, joined
end

function TaskQueue.stream(job, opts)
    opts = opts or {}
    local task, joined = TaskQueue.submit(job, opts)
    if opts.on_chunk then task:on("chunk", opts.on_chunk) end
    if opts.on_progress then task:on("progress", opts.on_progress) end
    if type(opts.on_finish) == "function" then
        task:on("done", function(ok, value)
            opts.on_finish(ok, value)
        end)
    end
    return task, joined
end

function TaskQueue.session(job, opts)
    opts = opts or {}
    opts.engine = opts.engine or "process"
    local task, joined = TaskQueue.submit(job, opts)
    local message_handler = opts.on_message or opts.on_chunk
    if type(message_handler) == "function" then task:on("chunk", message_handler) end
    if type(opts.on_finish) == "function" then
        task:on("done", function(ok, value)
            opts.on_finish(ok, value)
        end)
    end
    return task, joined
end

Batch.attach(TaskQueue, function(name, ch)
    if channels[name] == ch then
        channels[name] = nil
    end
end)

function TaskQueue.destroyChannel(name)
    local ch = channels[name]
    if not ch then return true end
    return ch:shutdown("channel_destroyed")
end

function TaskQueue.destroyAll()
    local all_stopped = true
    local channel_list = {}
    for _, ch in pairs(channels) do table.insert(channel_list, ch) end
    for _, ch in ipairs(channel_list) do
        if not ch:shutdown("all_channels_destroyed") then all_stopped = false end
    end
    return all_stopped
end

function TaskQueue.hasAnyTasks()
    local total_queued = 0
    local total_active = 0
    for _, ch in pairs(channels) do
        total_queued = total_queued + #ch.queue
        total_active = total_active + ch.active_workers
    end
    local is_busy = (total_queued > 0 or total_active > 0)
    return is_busy, total_queued, total_active
end

function TaskQueue.getEngineStatus()
    local status = {}
    for name, ch in pairs(channels) do
        status[name] = ch:get_status()
    end
    return status
end

function TaskQueue.delay(seconds, callback)
    local UIManager = require("ui/uimanager")
    local cancelled = false
    local fn = function()
        if not cancelled and type(callback) == "function" then
            callback()
        end
    end
    if UIManager and UIManager.scheduleIn then
        UIManager:scheduleIn(seconds, fn)
    end
    return function()
        cancelled = true
        if UIManager and UIManager.unschedule then
            UIManager:unschedule(fn)
        end
    end
end

TaskQueue.Task = Task
TaskQueue.Channel = Channel
TaskQueue.Engines = Engines

return TaskQueue
