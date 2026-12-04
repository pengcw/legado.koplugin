local UIManager = require("ui/uimanager")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local MessageBox = require("Legado/MessageBox")
local Backend = require("Legado/Backend")
local TaskProg = require("Legado.task.Progress")
local Device = require("device")
local BookSourceLogin = require("Legado.Helper.BookSourceLogin")
local Probe = require("Legado.Helper.Probe")

local M = {}
local generation = 0

local function close_for_action(widget)
    if widget then
        widget._legado_action_transition = true
        UIManager:close(widget)
    end
end

local function track_widget(widget, request_id)
    local on_close = widget.onCloseWidget
    widget.onCloseWidget = function(self, ...)
        if not self._legado_action_transition and generation == request_id then
            generation = generation + 1
        end
        if on_close then return on_close(self, ...) end
    end
    return widget
end

local function clean_http_url(value)
    if type(value) ~= "string" or value == "" then return nil end
    if value:match("^%s*<js>") or value:match("^%s*@js:") or value:match("^%s*js:") then
        return nil
    end
    local url = value:match("^%s*(https?://[^\r\n%s\"'<>{}\\]+)")
    if url then
        url = url:gsub("[;,%.]+$", "")
        if url:match("^https?://[%w%.%-_]+[%w/]") or url:match("^https?://[%w%.%-_]+$") then
            return url
        end
    end
    return nil
end

local function open_external_url(url)
    if not Device:canOpenLink() then
        return MessageBox:notice("当前设备无法打开外部网页登录页")
    end
    Device:openLink(url)
end

local function confirm_open_url(source, request)
    local url = type(request) == "table" and request.url
    local scheme = type(url) == "string" and url:match("^([%a][%w+%.%-]*):")
    scheme = scheme and scheme:lower()
    if not scheme or #url >= 65536 or url:find("[%c]")
            or scheme == "javascript" or scheme == "data" or scheme == "file"
            or scheme == "content" or scheme == "intent" then
        return MessageBox:notice("书源请求的链接无效或不支持")
    end
    if scheme == "legado" or scheme == "yuedu" then
        return MessageBox:notice("暂不支持通过 openUrl 导入 Legado 内容")
    end
    if not Device:canOpenLink() then
        return MessageBox:notice("当前设备无法打开外部链接")
    end
    local shown = url:gsub("[%c]", " ")
    if #shown > 240 then shown = shown:sub(1, 240) .. "…" end
    MessageBox:confirm(
        "书源「" .. tostring(source.bookSourceName or source.bookSourceUrl)
            .. "」请求打开外部链接：\n" .. shown,
        function(confirmed)
            if confirmed then
                local ok, opened = pcall(function() return Device:openLink(url) end)
                if not ok or opened == false then
                    MessageBox:notice("无法打开此链接")
                end
            end
        end
    )
end

M.confirmOpenUrl = confirm_open_url

local function handle_response(response, on_success)
    Backend:HandleResponse(response, on_success, function(err)
        local message = tostring(err or "未知错误"):gsub("^本地服务:%s*", "")
        MessageBox:error("书源操作失败：", message)
    end)
end

local function show_form(source, form, request_id)
    if generation ~= request_id then return end
    local rows = type(form.fields) == "table" and form.fields or {}
    local saved_values = type(form.values) == "table" and form.values or {}
    local login_url = clean_http_url(form.loginUrl)
    local fields, field_rows, action_rows = {}, {}, {}

    for _, row in ipairs(rows) do
        if type(row) == "table" then
            if row.type == "button" then
                action_rows[#action_rows + 1] = row
            else
                local name = row.name or row.key
                if type(name) == "string" and name ~= "" then
                    field_rows[#field_rows + 1] = row
                    fields[#fields + 1] = {
                        text = tostring(saved_values[name] or row.default or ""),
                        hint = row.title or row.label or name,
                        text_type = row.type == "password" and "password" or "text",
                    }
                end
            end
        end
    end

    if #action_rows == 0 and #fields > 0 then
        action_rows[1] = { name = "登录", title = "登录" }
    end

    local has_saved = BookSourceLogin.hasNonemptyValue(saved_values)
        or BookSourceLogin.hasNonemptyValue(form.session)
    if #fields == 0 and #action_rows == 0 and not login_url and not has_saved then
        return MessageBox:notice("该书源没有配置可用的登录表单")
    end

    local function execute_action(action, entered_values, title)
        local clean_action_url = clean_http_url(action)
        if clean_action_url then
            open_external_url(clean_action_url)
        else
            Backend:closeDbManager()
            require("Legado.spore.local.browser.task").run("正在执行：" .. tostring(title or (action and "书源动作" or "登录")), function()
                return Backend:loginBookSource({
                    bookSourceUrl = source.bookSourceUrl,
                    values = entered_values or {},
                    action = action,
                })
            end, function(state, response)
                if state == true then Backend:shutdownLocalWorker("source_changed") end
                if generation ~= request_id then return end
                if state == true then
                    handle_response(response, function(result)
                        if type(result) == "table" and type(result.reLoginView) == "table" then
                            Backend:closeDbManager()
                            return TaskProg.loading("刷新书源登录配置", function()
                                return Backend:getBookSourceLoginUi(source.bookSourceUrl)
                            end, function(ok, refreshed)
                                if not ok or generation ~= request_id then return end
                                handle_response(refreshed, function(updated)
                                    if type(updated) ~= "table" then return end
                                    if result.reLoginView.deltaUp == true then
                                        local values = updated.values or {}
                                        for _, row in ipairs(updated.fields or {}) do
                                            local name = row.name or row.key
                                            if name and entered_values and entered_values[name] ~= nil then
                                                values[name] = entered_values[name]
                                            end
                                        end
                                        updated.values = values
                                    end
                                    show_form(source, updated, request_id)
                                end)
                            end, nil, true)
                        end
                        if type(result) == "table" then
                            if type(result.preview) == "table"
                                    and type(result.preview.html) == "string" then
                                return require("Legado.spore.local.html_dialog").show(result.preview)
                            end
                            if type(result.openUrls) == "table" and result.openUrls[1] then
                                return confirm_open_url(source, result.openUrls[1])
                            end
                        end
                        local message = type(result) == "table" and result.message or "书源脚本执行完成"
                        message = tostring(message):gsub("Error:%s*当前仅支持网页只读预览，不支持等待网页交互验证",
                            "不支持交互webview")
                        MessageBox:info(message)
                    end)
                elseif type(response) == "string" then
                    MessageBox:error("书源操作失败：", response)
                end
            end, nil, true)
        end
    end

    if #fields == 0 and #action_rows > 2 then
        local Menu = require("ui/widget/menu")
        local item_table = {}
        for _, act in ipairs(action_rows) do
            table.insert(item_table, {
                text = act.title or act.label or act.name or "操作",
                action = act.action,
            })
        end
        local menu_dialog
        local menu = Menu:new{
            title = "书源操作：" .. tostring(source.bookSourceName or source.bookSourceUrl),
            item_table = item_table,
            items_per_page = 15,
            onMenuSelect = function(_, item)
                close_for_action(menu_dialog)
                execute_action(item.action, {}, item.text)
            end,
            close_callback = function()
                if menu_dialog then
                    UIManager:close(menu_dialog)
                    menu_dialog = nil
                end
            end,
        }
        track_widget(menu, request_id)
        menu_dialog = UIManager:show(menu) or menu
        return
    end

    local dialog
    local dialog_buttons = {}

    local function get_current_values()
        local values = {}
        if #field_rows > 0 and dialog and dialog.getFields then
            local entered = dialog:getFields() or {}
            for index, row in ipairs(field_rows) do
                values[row.name or row.key] = entered[index] or ""
            end
        end
        return values
    end

    local cred_info = type(form._cred_info) == "table" and form._cred_info or nil
    local ref_count = cred_info and (tonumber(cred_info.refCount) or 1) or 0
    local primary_action = action_rows[1]
    local row1 = {
        {
            text = "取消",
            callback = function() UIManager:close(dialog) end,
        }
    }
    if primary_action then
        local label = primary_action.title or primary_action.label or primary_action.name or "保存"
        if ref_count > 1 and #fields > 0 and not clean_http_url(primary_action.action) then
            label = label == "保存" and string.format("保存到 %d 个书架", ref_count)
                or string.format("%s（%d 个书架共用）", label, ref_count)
        end
        table.insert(row1, {
            text = label,
            callback = function()
                local values = get_current_values()
                close_for_action(dialog)
                execute_action(primary_action.action, values,
                    primary_action.title or primary_action.label or primary_action.name)
            end,
        })
    end
    table.insert(dialog_buttons, row1)

    if #action_rows > 1 then
        table.insert(dialog_buttons, {
            {
                text = string.format("更多操作 (%d)", #action_rows),
                callback = function()
                    local values = get_current_values()
                    close_for_action(dialog)
                    local utf8c = require("Legado/Helper/utf8proc")
                    local action_dialog
                    local rows, row, columns = {}, nil, nil
                    for _, act in ipairs(action_rows) do
                        local label = act.title or act.label or act.name or "操作"
                        local length = utf8c.len(label)
                        local count = length > 14 and 1 or (length > 7 and 2 or 4)
                        if not row or columns ~= count or #row == count then
                            row, columns = {}, count
                            rows[#rows + 1] = row
                        end
                        row[#row + 1] = {
                            text = label,
                            avoid_text_truncation = true,
                            callback = function()
                                close_for_action(action_dialog)
                                execute_action(act.action, values, label)
                            end,
                        }
                    end
                    action_dialog = require("Legado/Helper/BottomSheetDialog"):new{
                        title = "选择操作：" .. tostring(source.bookSourceName or source.bookSourceUrl),
                        buttons = rows,
                    }
                    track_widget(action_dialog, request_id)
                    UIManager:show(action_dialog)
                end,
            }
        })
    end

    if login_url then
        table.insert(dialog_buttons, {
            {
                text = "打开网页登录页",
                callback = function()
                    UIManager:close(dialog)
                    open_external_url(login_url)
                end,
            }
        })
    end

    if cred_info then
        table.insert(dialog_buttons, {
            {
                text = "忘记登录信息",
                callback = function()
                    close_for_action(dialog)
                    local db = Backend.dbManager
                    local shelf_id = Backend:getCurrentBookShelfId()
                    if not (db and type(db.removeBookSourceCredential) == "function") then
                        return MessageBox:notice("当前不支持清除登录")
                    end
                    local function do_remove(delete_shared, ok_msg)
                        local ok, err = db:removeBookSourceCredential(shelf_id, source.bookSourceUrl, delete_shared)
                        if not ok then
                            return MessageBox:error("清除失败：", tostring(err or "未知错误"))
                        end
                        Backend:shutdownLocalWorker("source_changed")
                        MessageBox:notice(ok_msg)
                    end
                    if ref_count <= 1 then
                        MessageBox:confirm("忘记该书源已保存的登录信息？不会清除当前会话。", function(confirmed)
                            if confirmed then do_remove(false, "已忘记登录信息") end
                        end)
                    else
                        local rm_dialog
                        rm_dialog = ButtonDialog:new{
                            title = string.format("当前登录信息被 %d 个书架共用。忘记登录信息不会清除当前会话。", ref_count),
                            buttons = {
                                {{
                                    text = "仅当前书架忘记",
                                    callback = function()
                                        UIManager:close(rm_dialog)
                                        do_remove(false, "已清除当前书架登录信息")
                                    end,
                                }},
                                {{
                                    text = string.format("所有 %d 个书架都忘记", ref_count),
                                    callback = function()
                                        UIManager:close(rm_dialog)
                                        do_remove(true, "已清除全部共享登录信息")
                                    end,
                                }},
                                {{
                                    text = "取消",
                                    callback = function() UIManager:close(rm_dialog) end,
                                }},
                            },
                        }
                        track_widget(rm_dialog, request_id)
                        UIManager:show(rm_dialog)
                    end
                end,
            }
        })
    end

    local title_prefix = #fields > 0 and "设置书源：" or "书源操作："
    local dialog_title = title_prefix .. tostring(source.bookSourceName or source.bookSourceUrl)
    if ref_count > 1 then
        dialog_title = dialog_title .. string.format("\n%d 个书架共用，保存将同步生效", ref_count)
    end

    if #fields > 0 then
        local InputDialogClass = #fields > 2
            and require("Legado.spore.local.scrollable_multiinput_dialog") or MultiInputDialog
        dialog = InputDialogClass:new{
            title = dialog_title,
            fields = fields,
            buttons = dialog_buttons,
            focused_field_idx = 1,
        }
    else
        dialog = ButtonDialog:new{
            title = dialog_title,
            buttons = dialog_buttons,
        }
    end
    track_widget(dialog, request_id)
    UIManager:show(dialog)
end

function M:show(source)
    local source_url = type(source) == "table" and (source.bookSourceUrl or source.url)
    if type(source_url) ~= "string" or source_url == "" then
        return MessageBox:notice("书源信息无效")
    end
    source = {
        bookSourceUrl = source_url,
        bookSourceName = source.bookSourceName or source.name,
    }

    generation = generation + 1
    local request_id = generation
    local t_open = Probe.start("SourceLogin", "打开书源登录", source.bookSourceName or source.bookSourceUrl, source.bookSourceUrl)
    Backend:closeDbManager()
    TaskProg.loading("读取书源登录配置", function()
        return Backend:getBookSourceLoginUi(source.bookSourceUrl)
    end, function(state, response)
        Probe.eventf("SourceLogin", "登录配置回调", source.bookSourceUrl,
            "state=%s gen_match=%s resp=%s",
            tostring(state), tostring(generation == request_id),
            type(response) == "table" and tostring(response.type or response.message) or tostring(response))
        if state == true and generation == request_id then
            Backend:HandleResponse(response, function(form)
                form = type(form) == "table" and form or {}
                local db = Backend.dbManager
                local shelf_id = Backend:getCurrentBookShelfId()
                local cred_info = (db and type(db.getBookSourceCredentialInfo) == "function")
                    and db:getBookSourceCredentialInfo(shelf_id, source.bookSourceUrl) or nil
                if cred_info then
                    form._cred_info = cred_info
                    Probe.done("SourceLogin", "打开书源登录", source.bookSourceUrl, t_open, "200 OK",
                        string.format("bound=true refCount=%d fields=%d", cred_info.refCount or 1, #(form.fields or {})))
                    return show_form(source, form, request_id)
                end
                local candidates = (db and type(db.listBookSourceCredentials) == "function")
                    and db:listBookSourceCredentials(source.bookSourceUrl) or {}
                if #candidates > 0 then
                    Probe.done("SourceLogin", "打开书源登录", source.bookSourceUrl, t_open, "200 OK",
                        string.format("bound=false candidates=%d", #candidates))
                    local pick_dialog
                    local buttons = {}
                    for _, cand in ipairs(candidates) do
                        local label = BookSourceLogin.summarizeCredential(cand.formData, form.fields, cand.updatedAt)
                        buttons[#buttons + 1] = {{
                            text = label,
                            callback = function()
                                close_for_action(pick_dialog)
                                local ok, err = db:bindBookSourceCredential(shelf_id, source.bookSourceUrl, cand.credentialId)
                                if not ok then
                                    return MessageBox:error("使用登录信息失败：", tostring(err or "未知错误"))
                                end
                                Backend:shutdownLocalWorker("source_changed")
                                MessageBox:notice("已使用已有登录信息")
                            end,
                        }}
                    end
                    buttons[#buttons + 1] = {{
                        text = "重新填写",
                        callback = function()
                            close_for_action(pick_dialog)
                            show_form(source, form, request_id)
                        end,
                    }}
                    buttons[#buttons + 1] = {{
                        text = "取消",
                        callback = function() UIManager:close(pick_dialog) end,
                    }}
                    pick_dialog = ButtonDialog:new{
                        title = "使用已有登录信息？",
                        buttons = buttons,
                    }
                    track_widget(pick_dialog, request_id)
                    UIManager:show(pick_dialog)
                    return
                end
                Probe.done("SourceLogin", "打开书源登录", source.bookSourceUrl, t_open, "200 OK",
                    string.format("bound=false candidates=0 fields=%d", #(form.fields or {})))
                show_form(source, form, request_id)
            end, function(err)
                local message = tostring(err or "未知错误"):gsub("^本地服务:%s*", "")
                Probe.fail("SourceLogin", "打开书源登录", source.bookSourceUrl, t_open, message)
                MessageBox:error("书源操作失败：", message)
            end)
        else
            Probe.fail("SourceLogin", "打开书源登录", source.bookSourceUrl, t_open,
                string.format("state=%s gen_match=%s err=%s", tostring(state), tostring(generation == request_id), tostring(response)))
            if generation == request_id and state == false and type(response) == "string" then
                MessageBox:error("读取登录配置失败：", response)
            end
        end
    end, nil, true)
end

return M
