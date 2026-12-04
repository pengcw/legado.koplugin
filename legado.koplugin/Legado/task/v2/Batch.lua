local socket = require("socket")
local Task = require("Legado.task.v2.Task").Task

local Batch = {}

function Batch.attach(Queue, clear_channel)
    local function _batchInProcess(items, worker_fn, opts)
        opts = opts or {}
        local total = items and #items or 0
        local results = {}
        local has_errors = false

        if total == 0 then
            if opts.on_finish then opts.on_finish(true, results) end
            return {
                tasks = {},
                cancel = function() end,
            }
        end

        local concurrency = math.max(1, tonumber(opts.concurrency) or 4)
        local finished_reported = false
        local function finish_batch(ok, res_or_err)
            if finished_reported then return end
            finished_reported = true
            if opts.on_finish then
                pcall(opts.on_finish, ok, res_or_err)
            end
        end

        local spawn_task = Queue.spawn(function(ctx)
            local cur_idx = 0
            local total_items = #items
            local finished_count = 0
            local workers_done = 0
            local copas = require("Legado.vendor.copas")
            local actual_concurrency = math.max(1, math.min(concurrency, total_items))
            local batch_results = {}
            local child_has_errors = false
            local waiter = coroutine.running()

            for _ = 1, actual_concurrency do
                copas.addthread(function()
                    while true do
                        if ctx.is_cancelled and ctx:is_cancelled() then break end
                        cur_idx = cur_idx + 1
                        local idx = cur_idx
                        if idx > total_items then break end

                        local item = items[idx]
                        local item_success = false
                        local item_res = nil

                        local ok, ret_val, extra_err = pcall(function()
                            return worker_fn(item, idx, ctx)
                        end)

                        if ok then
                            if ret_val == false and extra_err ~= nil then
                                item_success = false
                                item_res = extra_err
                                child_has_errors = true
                            else
                                item_success = true
                                item_res = ret_val
                            end
                        else
                            item_success = false
                            item_res = tostring(ret_val)
                            child_has_errors = true
                        end

                        if item_success then
                            batch_results[idx] = item_res
                        else
                            batch_results[idx] = nil
                        end

                        ctx.emit("__batch_item__", {
                            idx = idx,
                            success = item_success,
                            res = item_res,
                        })

                        finished_count = finished_count + 1
                        ctx.progress(finished_count / total_items, string.format("%d/%d", finished_count, total_items))
                    end
                    workers_done = workers_done + 1
                    if workers_done >= actual_concurrency and waiter then
                        copas.wakeup(waiter)
                    end
                end)
            end

            while workers_done < actual_concurrency do
                if ctx.is_cancelled and ctx:is_cancelled() then break end
                copas.sleep(0.1)
            end

            if ctx.throw_if_cancelled then
                ctx:throw_if_cancelled()
            end

            return {
                has_errors = child_has_errors,
                results = batch_results,
            }
        end, {
            timeout = opts.timeout,
            idle_timeout = opts.idle_timeout,
            priority = opts.priority,
        })

        spawn_task:on("__batch_item__", function(data)
            if data and type(data) == "table" then
                local idx = data.idx
                local success = data.success
                local res = data.res
                if success then
                    results[idx] = res
                else
                    has_errors = true
                    results[idx] = nil
                end
                if opts.on_item then
                    pcall(opts.on_item, idx, success, res)
                end
            end
        end)

        spawn_task:on("progress", function(ratio, _)
            if opts.on_progress then
                local done = math.floor(ratio * total + 0.5)
                pcall(opts.on_progress, ratio, done, total)
            end
        end)

        spawn_task:on("finish", function(res)
            if type(res) == "table" and res.results ~= nil then
                finish_batch(not res.has_errors, res.results)
            else
                finish_batch(not has_errors, results)
            end
        end)

        spawn_task:on("error", function(err)
            finish_batch(false, err)
        end)

        spawn_task:on("cancel", function(reason)
            finish_batch(false, reason or "cancelled")
        end)

        spawn_task:on("timeout", function()
            finish_batch(false, "timeout")
        end)

        return {
            task = spawn_task,
            tasks = { spawn_task },
            cancel = function(reason)
                spawn_task:cancel(reason or "batch_cancelled")
            end,
        }
    end

    Queue._batchInProcess = _batchInProcess

    function Queue.batch(items, worker_fn, opts)
        opts = opts or {}
        local engine = opts.engine or "copas"
        if engine == "copas" or engine == "subprocess" then
            return _batchInProcess(items, worker_fn, opts)
        end

        local total = items and #items or 0
        local results = {}
        local finished_count = 0
        local has_errors = false

        if total == 0 then
            if opts.on_finish then opts.on_finish(true, results) end
            return {
                tasks = {},
                cancel = function() end,
            }
        end

        local ch_name = "batch_" .. string.format("%d_%d", math.floor(socket.gettime() * 1000), math.random(100, 999))
        local ch = Queue.channel(ch_name, {
            max_workers = opts.concurrency or 4,
            retry = opts.retry,
        })
        local batch_tasks = {}
        local batch_task = Task:new(function() end, {
            id = ch_name,
            engine = engine,
        })
        batch_task:transition(Task.STATE.RUNNING)
        local batch_group = batch_task:get_children_group()
        local batch_finish_reported = false

        local function report_batch_finish(ok, value)
            if batch_finish_reported then return end
            batch_finish_reported = true
            if opts.on_finish then
                pcall(opts.on_finish, ok, value)
            end
        end

        local function clear_batch_channel()
            if clear_channel then clear_channel(ch_name, ch) end
        end

        batch_task:on("children_done", function()
            if batch_task.state == Task.STATE.CANCELLING then
                clear_batch_channel()
                batch_task:transition(Task.STATE.CANCELLED, nil, batch_task.cancel_reason)
            end
        end)

        batch_task:on("cancel", function(reason)
            report_batch_finish(false, reason or "cancelled")
        end)

        local function check_batch_finish()
            if finished_count == total
                    and not batch_task:is_done()
                    and batch_task.state ~= Task.STATE.CANCELLING then
                if has_errors then
                    batch_task:transition(Task.STATE.FAILED, nil, "batch_item_failed")
                else
                    batch_task:transition(Task.STATE.COMPLETED, results)
                end
                report_batch_finish(not has_errors, results)
                clear_batch_channel()
            end
        end

        local task_engine = (engine == "process") and "process" or "main"
        batch_task.engine_handle = {
            cancel = function(_, reason)
                ch:clear()
                batch_group:cancel(reason or "batch_cancelled")
            end,
        }

        for idx, item in ipairs(items) do
            local task = ch:submit(function(ctx)
                return worker_fn(item, idx, ctx)
            end, {
                engine = task_engine,
                result_codec = opts.result_codec,
                priority = opts.priority or 0,
                retry = opts.retry,
                timeout = opts.timeout,
                idle_timeout = opts.idle_timeout,
            })

            local is_finalized = false
            local function finalize(success, res_or_err)
                if is_finalized then return end
                is_finalized = true
                finished_count = finished_count + 1
                if success then
                    results[idx] = res_or_err
                else
                    has_errors = true
                    results[idx] = nil
                end
                if opts.on_item then pcall(opts.on_item, idx, success, res_or_err) end
                if opts.on_progress then pcall(opts.on_progress, finished_count / total, finished_count, total) end
                check_batch_finish()
            end

            task:on("finish", function(res)
                finalize(true, res)
            end)

            task:on("final_error", function(err)
                finalize(false, err)
            end)

            task:on("error", function(err)
                if not (task.retry and (task.retry.max or 0) > 0 and task.retry.current <= task.retry.max) then
                    finalize(false, err)
                end
            end)

            task:on("cancel", function(reason)
                finalize(false, reason or "cancelled")
            end)

            task:on("timeout", function()
                finalize(false, "timeout")
            end)

            table.insert(batch_tasks, task)
            batch_group:add(task)
        end

        return {
            task = batch_task,
            tasks = batch_tasks,
            cancel = function(reason)
                if not batch_task:is_done() then
                    batch_task:cancel(reason or "batch_cancelled")
                else
                    batch_group:cancel(reason or "batch_cancelled")
                end
            end,
        }
    end
end

return Batch
