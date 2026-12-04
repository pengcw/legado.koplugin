
local M = {}

local copas_checked = false
local copas_mod = nil
local pump_running = false
local expedite_pump

local PUMP_BUDGET_SEC = 0.006
local PUMP_MAX_STEPS = 16
local PUMP_MIN_INTERVAL = 0.02
local PUMP_MID_INTERVAL = 0.05
local PUMP_MAX_INTERVAL = 0.10

function M.get_loaded()
    if copas_mod then return copas_mod end
    local loaded = package.loaded["Legado.vendor.copas"]
    if type(loaded) == "table" then
        copas_mod = loaded
        copas_checked = true
        return copas_mod
    end
    return nil
end

function M.get()
    if copas_mod then return copas_mod end
    if not copas_checked then
        copas_checked = true
        local ok, loaded = pcall(require, "Legado.vendor.copas")
        if ok and type(loaded) == "table" then
            copas_mod = loaded
        end
    end
    return copas_mod
end

function M.is_copas()
    local co = coroutine.running()
    if not co then return false end
    local copas = M.get_loaded()
    if not copas then return false end
    if copas.running then return true end
    if copas._active_threads and copas._active_threads[co] then return true end
    return false
end

function M.ensure_pump(UIManager)
    if pump_running then
        if expedite_pump then expedite_pump() end
        return
    end
    local copas = M.get()
    if not copas or copas.finished() then return end

    pump_running = true
    local idle_ticks = 0
    local pending_tick, pump_copas

    local function schedule_tick(delay)
        local function tick()
            if pending_tick ~= tick then return end
            pending_tick, expedite_pump = nil, nil
            pump_copas()
        end
        pending_tick = tick
        if delay > PUMP_MIN_INTERVAL then
            expedite_pump = function()
                pending_tick, expedite_pump = nil, nil
                if UIManager.unschedule then UIManager:unschedule(tick) end
                idle_ticks = 0
                schedule_tick(0)
            end
        end
        if delay == 0 and UIManager.nextTick then
            UIManager:nextTick(tick)
        else
            UIManager:scheduleIn(delay, tick)
        end
    end

    pump_copas = function()
        if copas.finished() then
            pump_running = false
            return
        end

        local did_work = false
        local t0 = copas.gettime()
        for _ = 1, PUMP_MAX_STEPS do
            local stepped = copas.step(0)
            if stepped then
                did_work = true
            else
                break
            end
            if copas.finished() or (copas.gettime() - t0) >= PUMP_BUDGET_SEC then
                break
            end
        end

        if not copas.finished() and UIManager and UIManager.scheduleIn then
            local next_delay
            if did_work then
                idle_ticks = 0
                next_delay = PUMP_MIN_INTERVAL
            else
                idle_ticks = idle_ticks + 1
                next_delay = (idle_ticks >= 4) and PUMP_MAX_INTERVAL or PUMP_MID_INTERVAL
            end
            schedule_tick(next_delay)
        else
            pump_running = false
        end
    end

    if UIManager and (UIManager.nextTick or UIManager.scheduleIn) then
        schedule_tick(0)
    else
        pump_running = false
    end
end

return M
