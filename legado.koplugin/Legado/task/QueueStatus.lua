local UIManager = require("ui/uimanager")
local Menu = require("ui/widget/menu")
local ButtonDialog = require("ui/widget/buttondialog")
local TaskQueue = require("Legado.task.v2")
local TaskProg = require("Legado.task.Progress")
local MessageBox = require("Legado/MessageBox")
local PlgState = require("Legado/PlgState")

local QueueStatus = {}
local active_menu

local CHANNEL_LABELS = {
    Menu_Covers = "[封面] 封面下载",
    progress_sync = "[进度同步] 阅读进度",
    BookSourcesAndRules = "[书源同步] 书源与规则",
    ui_loading = "[前台加载] 加载任务",
    spawn_keyed = "[系统] 后台任务",
    local_worker = "[本地解析] 常驻会话",
}

function QueueStatus.formatChannelName(ch_name)
    if type(ch_name) ~= "string" then return tostring(ch_name) end
    if CHANNEL_LABELS[ch_name] then return CHANNEL_LABELS[ch_name] end
    if ch_name:match("^cbz_") then return "[漫画打包] 章节图片" end

    local bulk_id = ch_name:match("^PreloadBulk_(.*)")
    local preload_id = not bulk_id and ch_name:match("^Preload_(.*)") or nil
    local book_id = bulk_id or preload_id
    if book_id then
        local prefix = bulk_id and "[缓存]" or "[预读]"
        local book_name = book_id
        local ok_mod, Backend = pcall(require, "Legado/Backend")
        if ok_mod and Backend and type(Backend.getBookInfoCache) == "function" then
            local ok, book_info = pcall(Backend.getBookInfoCache, Backend, book_id)
            if ok and type(book_info) == "table" and book_info.name then
                book_name = "《" .. book_info.name .. "》"
            end
        end
        return prefix .. " " .. book_name
    end
    return ch_name
end

function QueueStatus.formatProgress(running_item)
    if type(running_item) ~= "table" then return nil end
    local ratio = tonumber(running_item.progress_ratio)
    local msg = type(running_item.progress_msg) == "string" and running_item.progress_msg ~= ""
        and running_item.progress_msg or nil
    if ratio and ratio >= 0 then
        local pct = math.min(100, math.max(0, math.floor(ratio * 100 + 0.5)))
        if msg then
            return string.format("%d%% (%s)", pct, msg)
        end
        return string.format("%d%%", pct)
    end
    return msg
end

local function format_pause_label(status)
    if status.pause_reason == "network_disconnected" or status.pause_reason == "suspend" then
        return "已暂停（断网）"
    end
    return "已暂停"
end

local function format_mandatory(status)
    local active = status.active_workers or 0
    local max_w = status.max_workers or 1
    local queued = status.queued_tasks or 0
    local parts = {}
    if status.is_paused then
        parts[#parts + 1] = format_pause_label(status)
    elseif active > 0 then
        parts[#parts + 1] = string.format("运行 %d/%d", active, max_w)
    else
        parts[#parts + 1] = "空闲"
    end
    if status.batch_total and status.batch_total > 0 then
        parts[#parts + 1] = string.format("%d/%d", status.batch_done or 0, status.batch_total)
    elseif queued > 0 then
        parts[#parts + 1] = string.format("排队 %d", queued)
    end
    local running = status.running or {}
    if #running == 1 then
        local prog = QueueStatus.formatProgress(running[1])
        if prog then parts[#parts + 1] = prog end
    end
    return table.concat(parts, " · ")
end

function QueueStatus.buildChannelEntries(engine_status)
    engine_status = engine_status or TaskQueue.getEngineStatus()
    local entries = {}
    for ch_name, status in pairs(engine_status) do
        local active = status.active_workers or 0
        local queued = status.queued_tasks or 0
        local has_work = (active > 0 or queued > 0 or status.is_paused == true)
        if has_work then
            entries[#entries + 1] = {
                name = ch_name,
                display_name = QueueStatus.formatChannelName(ch_name),
                mandatory = format_mandatory(status),
                status = status,
                weight = (active * 1000) + (queued * 10) + (status.is_paused and 5 or 0),
            }
        end
    end
    table.sort(entries, function(a, b)
        if a.weight ~= b.weight then return a.weight > b.weight end
        return a.name < b.name
    end)
    return entries
end

function QueueStatus.formatChannelDetail(entry)
    local status = entry.status or {}
    local pause_suffix = status.is_paused and ("（" .. format_pause_label(status) .. "）") or ""
    local count_str = (status.batch_total and status.batch_total > 0)
        and string.format("进度 %d/%d", status.batch_done or 0, status.batch_total)
        or string.format("排队 %d", status.queued_tasks or 0)
    local lines = {
        string.format("%s%s", entry.display_name, pause_suffix),
        string.format("并发 %d/%d · %s", status.active_workers or 0, status.max_workers or 1, count_str),
    }
    local running = status.running or {}
    if #running > 0 then
        for i, r in ipairs(running) do
            local parts = { string.format("任务 %d", i), string.format("%.1fs", r.elapsed or 0) }
            local prog = QueueStatus.formatProgress(r)
            if prog then parts[#parts + 1] = prog end
            if (r.retry or 0) > 0 then parts[#parts + 1] = string.format("重试 %d", r.retry) end
            lines[#lines + 1] = "• " .. table.concat(parts, " · ")
        end
    elseif (status.queued_tasks or 0) > 0 then
        lines[#lines + 1] = string.format("• %d 个任务等待中", status.queued_tasks)
    else
        lines[#lines + 1] = "• 暂无运行中任务"
    end
    return table.concat(lines, "\n")
end

function QueueStatus.formatBookFooterStatus(book_id)
    if type(book_id) ~= "string" or book_id == "" then return nil end
    local bulk = TaskQueue.getChannel("PreloadBulk_" .. book_id)
    if bulk then
        local st = bulk:get_status()
        local active, queued = st.active_workers or 0, st.queued_tasks or 0
        if active > 0 or queued > 0 then
            local icon = st.is_paused and "⏸" or "↓"
            if st.batch_total and st.batch_total > 0 then
                return string.format("%s %d/%d", icon, st.batch_done or 0, st.batch_total)
            end
            return string.format("%s %d", icon, active + queued)
        end
    end

    local preload = TaskQueue.getChannel("Preload_" .. book_id)
    if preload then
        local st = preload:get_status()
        local active, queued = st.active_workers or 0, st.queued_tasks or 0
        if active > 0 or queued > 0 then
            return string.format("%s %d", st.is_paused and "⏸" or "↓", active + queued)
        end
    end

    local pt = PlgState._preload_task
    if pt and pt._book_cache_id == book_id and not (pt.is_done and pt:is_done()) then
        local pending = 0
        if type(pt._pending_chapter_indexes) == "table" then
            for _ in pairs(pt._pending_chapter_indexes) do pending = pending + 1 end
        end
        return pending > 0 and string.format("↓ %d", pending) or "↓"
    end
    return "↓ 0"
end

function QueueStatus.watchChannel(ch_name, title, on_done_refresh)
    local ch = TaskQueue.getChannel(ch_name)
    if not ch or not ch:hasTasks() then
        MessageBox:notice("该任务已结束")
        if type(on_done_refresh) == "function" then on_done_refresh() end
        return false
    end

    local function format_channel_msg(channel)
        local st = channel:get_status()
        return string.format("%s\n%s", title or ch_name, format_mandatory(st))
    end

    local detached = false
    local tick
    local spinner = TaskProg.showSpinner(format_channel_msg(ch), {
        dismissable = true,
        dismiss_callback = function()
            detached = true
            if tick then UIManager:unschedule(tick) end
        end,
    })

    tick = function()
        if detached then return end
        local cur = TaskQueue.getChannel(ch_name)
        if not cur or not cur:hasTasks() then
            detached = true
            if spinner then spinner:close(); spinner = nil end
            if type(on_done_refresh) == "function" then on_done_refresh() end
            return
        end
        if spinner and spinner.setMessage then
            spinner:setMessage(format_channel_msg(cur))
        end
        UIManager:scheduleIn(0.8, tick)
    end
    UIManager:scheduleIn(0.8, tick)
    return true
end

function QueueStatus:show(opts)
    opts = opts or {}
    if active_menu and not active_menu._is_closed then
        active_menu._is_closed = true
        UIManager:close(active_menu)
    end
    active_menu = nil
    local half_width = opts.half_width == true
    local menu
    local refresh_menu

    local function toggle_single_channel(entry)
        local ch = TaskQueue.getChannel(entry.name)
        if not ch then
            MessageBox:notice("该通道已结束")
            return refresh_menu()
        end
        if ch.paused then
            ch:resume()
            MessageBox:notice("已恢复：" .. entry.display_name)
        else
            ch:pause()
            MessageBox:notice("已暂停：" .. entry.display_name)
        end
        refresh_menu()
    end

    local function open_channel_actions(entry)
        local ch = TaskQueue.getChannel(entry.name)
        if not ch then
            MessageBox:notice("任务已结束")
            return refresh_menu()
        end

        local status = ch:get_status()
        entry.status = status
        local dialog
        local function close_and_refresh()
            if dialog then UIManager:close(dialog) end
            refresh_menu()
        end

        local is_managed = status.managed == true
        local buttons = {}
        if not is_managed and ch:hasTasks() and not status.is_paused then
            buttons[#buttons + 1] = { {
                text = "查看进度",
                callback = function()
                    if dialog then UIManager:close(dialog) end
                    QueueStatus.watchChannel(entry.name, entry.display_name, refresh_menu)
                end,
            } }
        end

        if not is_managed then
            buttons[#buttons + 1] = { {
                text = status.is_paused and "恢复" or "暂停",
                callback = function()
                    if dialog then UIManager:close(dialog) end
                    toggle_single_channel(entry)
                end,
            } }
        end

        if not is_managed and (status.active_workers or 0) > 0 and (status.queued_tasks or 0) > 0 then
            buttons[#buttons + 1] = { {
                text = string.format("清空排队（%d）", status.queued_tasks),
                callback = function()
                    ch:clearPending("user_cleared")
                    MessageBox:notice("已清空排队：" .. entry.display_name)
                    close_and_refresh()
                end,
            } }
        end

        buttons[#buttons + 1] = { {
            text = "取消任务",
            callback = function()
                if dialog then UIManager:close(dialog) end
                MessageBox:confirm("取消「" .. entry.display_name .. "」？", function(is_ok)
                    if is_ok then
                        if type(ch.on_stop) == "function" then
                            pcall(ch.on_stop)
                        else
                            TaskQueue.destroyChannel(entry.name)
                        end
                        MessageBox:notice("已取消：" .. entry.display_name)
                        refresh_menu()
                    end
                end)
            end,
        } }

        buttons[#buttons + 1] = { {
            text = "关闭",
            callback = function()
                if dialog then UIManager:close(dialog) end
            end,
        } }

        dialog = ButtonDialog:new{
            title = QueueStatus.formatChannelDetail(entry),
            title_align = "left",
            buttons = buttons,
        }
        UIManager:show(dialog)
    end

    local function build_menu_data()
        local entries = QueueStatus.buildChannelEntries(TaskQueue.getEngineStatus())
        local total_active, total_queued = 0, 0
        for _, entry in ipairs(entries) do
            total_active = total_active + (entry.status.active_workers or 0)
            total_queued = total_queued + (entry.status.queued_tasks or 0)
        end
        local subtitle = (total_active > 0 or total_queued > 0)
            and string.format("运行 %d · 排队 %d", total_active, total_queued)
            or nil

        local items = {}
        if #entries == 0 then
            items[1] = {
                text = "暂无后台任务",
                dim = true,
                select_enabled = false,
            }
        else
            for _, entry in ipairs(entries) do
                items[#items + 1] = {
                    text = entry.display_name,
                    mandatory = entry.mandatory,
                    callback = function() open_channel_actions(entry) end,
                    hold_callback = (not entry.status.managed)
                        and function() toggle_single_channel(entry) end or nil,
                }
            end
        end

        return items, subtitle
    end

    refresh_menu = function(manual)
        if not menu or menu._is_closed then return end
        local items, subtitle = build_menu_data()
        menu.subtitle = subtitle
        if menu.title_bar and menu.title_bar.setSubTitle then
            menu.title_bar:setSubTitle(subtitle or "")
        end
        menu:switchItemTable(nil, items, -1)
        if manual then
            MessageBox:notice(items[1] and items[1].select_enabled == false and "暂无任务" or "已刷新")
        end
    end

    local initial_items, initial_subtitle = build_menu_data()
    local menu_opts = {
        name = "queue_status",
        title = "后台任务",
        subtitle = initial_subtitle,
        item_table = initial_items,
        align_baselines = true,
        is_borderless = not half_width,
        is_popout = half_width,
        covers_fullscreen = not half_width,
        title_bar_fm_style = not half_width or nil,
        onMenuSelect = function(_, item)
            if item and item.callback then item.callback() end
            return true
        end,
        onMenuHold = function(_, item)
            if item and item.hold_callback then item.hold_callback() end
            return true
        end,
        close_callback = function()
            menu._is_closed = true
            if active_menu == menu then active_menu = nil end
            UIManager:close(menu)
        end,
    }
    if half_width then
        local Screen = require("device").screen
        menu_opts.width = math.floor(Screen:getWidth() * 0.5)
        menu_opts.height = Screen:getHeight()
    end
    menu = Menu:new(menu_opts)
    if half_width and menu[1] then menu[1].radius = 0 end
    local TitleBarActions = require("Legado.Helper.TitleBarActions")
    TitleBarActions.apply(menu, {
        {
            id = "refresh",
            icon = "cre.render.reload",
            callback = function() refresh_menu(true) end,
        },
    })

    local DPadFocus = require("Legado.Helper.DPadFocus")
    DPadFocus.bindMenuToggle(menu)
    DPadFocus.bindRightHoldOrMove(menu, Menu.onRight)
    DPadFocus.bindKeyboard(menu, "ForceRefresh", { { "F5" }, { "r" } }, function() refresh_menu(true) end)

    active_menu = menu
    UIManager:show(menu)
    return menu
end

return QueueStatus
