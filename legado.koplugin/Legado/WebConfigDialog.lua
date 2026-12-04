local UIManager = require("ui/uimanager")
local Menu = require("ui/widget/menu")
local Device = require("device")
local util = require("util")
local ButtonDialog = require("ui/widget/buttondialog")
local Text = require("ui/widget/textwidget")
local Horizontal = require("ui/widget/horizontalgroup")
local Span = require("ui/widget/horizontalspan")
local Font = require("ui/font")
local Size = require("ui/size")
local Icons = require("Legado.res.icons")
local Backend = require("Legado/Backend")
local MessageBox = require("Legado/MessageBox")
local H = require("Legado/Helper")

local M = {
    refresh_library = nil,
    manager_menu = nil,
}

local TYPE_LABELS = {
    [1] = "手机阅读",
    [2] = "Reader3/Rust",
    [3] = "轻阅读",
}

local function formatShortUrl(url)
    if not (H.is_str(url) and url ~= "") then return "" end
    return url:gsub("^https?://", ""):gsub("/+$", "")
end

function M:openWebConfigTypeSelector()
    local dialog
    local on_select = function(server_type)
        UIManager:close(dialog)
        self:openWebConfigEditorWithType(nil, nil, server_type, false)
    end
    dialog = ButtonDialog:new{
        title = "选择服务类型",
        title_align = "center",
        buttons = {
            {{ text = "手机阅读 · Legado 安卓端 Web 服务", align = "left", callback = function() on_select(1) end }},
            {{ text = "Reader3 / Rust · 阅读网页版后端", align = "left", callback = function() on_select(2) end }},
            {{ text = "轻阅读 · QRead 网页版后端", align = "left", callback = function() on_select(3) end }},
        },
    }
    UIManager:show(dialog)
end

function M:getUrlHintByType(server_type)
    local hints = {
        [1] = "如：http://192.168.1.5:1122",
        [2] = "如：http://127.0.0.1:1122（自动补 /reader3）",
        [3] = "如：http://127.0.0.1:1122（自动补 /api/5）",
    }
    return hints[server_type] or "必填"
end

function M:switchToConfig(config_name, parent_dialog)
    MessageBox:confirm(
        string.format("确定要切换到配置 \"%s\" 吗？", config_name),
        function(result)
            if not result then return end
            Backend:HandleResponse(Backend:switchWebConfig(config_name), function(_)
                if parent_dialog then UIManager:close(parent_dialog) end
                local refresh = self.refresh_library
                if self.manager_menu then
                    self.manager_menu:onClose()
                end
                MessageBox:notice("配置切换成功")
                if H.is_func(refresh) then refresh() end
            end, function(err_msg)
                MessageBox:error("切换失败：", tostring(err_msg))
            end)
        end, {
            ok_text = "切换",
            cancel_text = "取消",
        })
end

function M:confirmDeleteConfig(config_name, parent_dialog)
    MessageBox:confirm(
        string.format("确定要删除配置 \"%s\" 吗？", config_name),
        function(result)
            if not result then return end
            Backend:HandleResponse(Backend:deleteWebConfig(config_name), function(_)
                if parent_dialog then UIManager:close(parent_dialog) end
                MessageBox:notice("配置删除成功")
                self:openWebConfigManager(self.refresh_library)
            end, function(err_msg)
                MessageBox:error("删除失败：", tostring(err_msg))
            end)
        end, {
            ok_text = "删除",
            cancel_text = "取消",
        })
end

function M:openConfigActionDialog(config_name, config)
    local dialog
    local type_label = TYPE_LABELS[config and config.type] or "未知类型"
    local url_str = config and config.url or ""
    local title = string.format("%s [%s]", config_name, type_label)
    if url_str ~= "" then title = title .. "\n" .. url_str end
    dialog = ButtonDialog:new{
        title = title,
        title_align = "center",
        buttons = {{
            { text = "切换为当前", callback = function()
                self:switchToConfig(config_name, dialog)
            end },
            { text = "编辑", callback = function()
                UIManager:close(dialog)
                self:openWebConfigEditorWithType(config_name, config, config.type, false)
            end },
            { text = "取消", callback = function()
                UIManager:close(dialog)
            end },
        }},
    }
    UIManager:show(dialog)
end

function M:openWebConfigManager(callback)
    if self.manager_menu then self.manager_menu:onClose() end
    self.refresh_library = callback

    local settings = Backend:getSettings()
    local web_configs = settings.web_configs or {}
    local current_name = settings.current_conf_name

    local entries = {}
    for name, cfg in pairs(web_configs) do
        entries[#entries + 1] = {
            name = name,
            config = cfg,
            is_current = (name == current_name),
        }
    end
    table.sort(entries, function(a, b)
        if a.is_current ~= b.is_current then return a.is_current end
        return a.name < b.name
    end)

    local items = {}
    for _, entry in ipairs(entries) do
        local cfg = entry.config or {}
        local type_label = TYPE_LABELS[cfg.type] or "未知"
        local prefix = entry.is_current and (Icons.UNICODE_STAR .. " ") or (Icons.UNICODE_STAR_OUTLINE .. " ")
        items[#items + 1] = {
            text = prefix .. entry.name,
            service_type = type_label,
            address = formatShortUrl(cfg.url),
            bold = entry.is_current or nil,
            config_name = entry.name,
            config = cfg,
            is_current = entry.is_current,
        }
    end

    if #items == 0 then
        items[1] = {
            text = Icons.FA_PLUS .. " 暂无服务配置 · 点击新增",
            is_empty_add = true,
        }
    end

    local subtitle = #entries > 0
        and string.format("当前：%s", current_name or "未选择")
        or "点击左上角 + 或下方提示新增服务"

    local menu
    menu = Menu:new{
        title = "服务设置",
        subtitle = subtitle,
        item_table = items,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        is_borderless = true,
        covers_fullscreen = true,
        title_bar_fm_style = true,
        is_enable_shortcut = false,
        single_line = true,
        _recalculateDimen = function(list)
            local page = list.page
            Menu._recalculateDimen(list)
            if items[1].is_empty_add then return end
            list.perpage = math.max(1, math.floor(list.perpage / 2))
            list.item_dimen.h = math.floor(list.available_height / list.perpage)
            list.page_num = list:getPageNumber(#items)
            list.page = math.min(page, list.page_num)
        end,
        updateItems = function(list, ...)
            Menu.updateItems(list, ...)
            local Vertical = require("ui/widget/verticalgroup")
            local Left = require("ui/widget/container/leftcontainer")
            local Icon = require("ui/widget/iconwidget")
            local arrow_size = Device.screen:scaleBySize(16)
            local gap = Size.span.horizontal_small
            for _, row in ipairs(list.item_group) do
                local entry = row.entry
                if entry.service_type then
                    local width = row.content_width
                    local label = Text:new{
                        text = entry.service_type,
                        face = Font:getFace(row.infont, math.max(10, row.infont_size - 2)),
                    }
                    local trailing = Horizontal:new{ align = "center", label, Span:new{ width = gap },
                        Icon:new{ icon = "chevron.right", width = arrow_size, height = arrow_size },
                    }
                    local trailing_width = trailing:getSize().w
                    local text_width = math.max(1, width - trailing_width - gap)
                    local details = Vertical:new{ align = "left",
                        Text:new{ text = entry.text, face = Font:getFace(row.font, row.font_size + 1), bold = entry.bold, max_width = text_width },
                        Text:new{ text = entry.address, face = row.info_face, max_width = text_width },
                    }
                    local container = row._underline_container
                    container[1]:free()
                    container[1] = Left:new{ dimen = container.dimen:copy(), Horizontal:new{
                        align = "center", details,
                        Span:new{ width = math.max(0, width - details:getSize().w - trailing_width) }, trailing,
                    } }
                end
            end
        end,
        title_bar_left_icon = "plus",
        init = function(list)
            Menu.init(list)
            local button = list.title_bar.left_button
            local FS = require("Legado.Helper.FS")
            local Env = require("Legado.Helper.Env")
            local icon = require("ui/widget/iconwidget"):new{
                file = FS.joinPath(Env.getPluginDirectory(), "Legado/res/icons/service_add.svg"),
                width = button.width,
                height = button.height,
            }
            button.image:free()
            button.image = icon
            button.horizontal_group[2] = icon
            button:update()
        end,
        onLeftButtonTap = function() self:openWebConfigTypeSelector() end,
        onMenuSelect = function(_, item)
            if item.is_empty_add then
                self:openWebConfigTypeSelector()
            elseif item.is_current then
                self:openWebConfigEditorWithType(item.config_name, item.config, item.config.type, true)
            else
                self:openConfigActionDialog(item.config_name, item.config)
            end
            return true
        end,
        close_callback = function()
            if self.manager_menu == menu then
                self.manager_menu = nil
                self.refresh_library = nil
            end
        end,
    }
    local DPadFocus = require("Legado.Helper.DPadFocus")
    DPadFocus.bindKeyboard(menu, "AddService", { { "a" }, { "+" } }, function()
        self:openWebConfigTypeSelector()
    end)
    self.manager_menu = menu
    UIManager:show(menu)
end

function M:openWebConfigEditorWithType(config_name, config, server_type, is_current)
    local is_edit = config_name ~= nil
    local name_input = config_name or ""
    local url_input = config and config.url or ""
    local desc_input = config and config.desc or ""
    local username_input = config and config.user or ""
    local password_input = config and config.pwd or ""

    local current_type = is_edit and (config and config.type or 1) or server_type
    local title = string.format("%s配置 · %s",
        is_edit and "编辑" or "新增",
        TYPE_LABELS[current_type] or "未知类型")

    local fields = {
        { label = "名称", text = name_input, hint = "必填" },
        { label = "地址", text = url_input, hint = self:getUrlHintByType(current_type), input_type = "text" },
    }

    if current_type == 2 or current_type == 3 then
        local hint_info = current_type == 2 and "选填" or "必填"
        fields[#fields + 1] = { label = "用户", text = username_input, hint = hint_info }
        fields[#fields + 1] = { label = "口令", text = password_input, hint = hint_info, text_type = "password" }
    end
    fields[#fields + 1] = { label = "描述", text = desc_input, hint = "选填，如：家中 Wi-Fi 使用" }

    local dialog
    local buttons = {}
    local aux_row = {}
    if current_type == 1 then
        aux_row[#aux_row + 1] = {
            text = "扫描局域网",
            callback = function()
                self:scanLanServers(dialog, is_edit and 1 or 2)
            end,
        }
    end
    if is_edit and not is_current then
        aux_row[#aux_row + 1] = {
            text = "删除",
            callback = function()
                self:confirmDeleteConfig(config_name, dialog)
            end,
        }
    end
    if #aux_row > 0 then buttons[#buttons + 1] = aux_row end

    buttons[#buttons + 1] = {
        {
            text = "取消",
            callback = function() UIManager:close(dialog) end,
        },
        {
            text = is_edit and "保存" or "创建",
            is_enter_default = true,
            callback = function()
                self:handleConfigSave(dialog, config_name, config, current_type, is_edit, is_current)
            end,
        },
    }

    if is_edit then table.remove(fields, 1) end
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local Dialog = MultiInputDialog:extend{}
    function Dialog:init()
        MultiInputDialog.init(self)
        local CenterContainer = require("ui/widget/container/centercontainer")
        local Geom = require("ui/geometry")
        local face = Font:getFace("smallinfofont")
        local gap = Size.span.horizontal_small
        local sample = Text:new{ text = "名称", face = face }
        local column = sample:getWidth() + gap
        sample:free()
        local function row(caption, value)
            local label = Text:new{ text = caption, face = face }
            local label_width = label:getWidth()
            local has_inline_toggle = value._password_toggle and value._verticalgroup
            if has_inline_toggle then
                label = CenterContainer:new{
                    dimen = Geom:new{ w = label_width, h = value._frame_textwidget:getSize().h }, label,
                }
            end
            return Horizontal:new{ align = has_inline_toggle and "top" or "center",
                Span:new{ width = math.max(0, column - gap - label_width) },
                label, Span:new{ width = gap }, value }
        end
        local group = self.dialog_frame[1]
        local holders = {}
        for idx = 2, #group do
            local child = group[idx]
            if type(child) == "table" and child[1] ~= nil then
                holders[child[1]] = child
            end
        end
        for i, input in ipairs(self.input_fields) do
            input.width = input.width - column
            input.height = nil
            input._check_button = nil
            input:initTextBox(input.text)
            local holder = holders[input]
            if holder then
                holder[1] = row(fields[i].label, input)
                holder.dimen.h = holder[1]:getSize().h
            end
        end
        if is_edit then
            local width = group[2][1]:getSize().w
            local value = require("ui/widget/textboxwidget"):new{
                text = name_input, face = face,
                fgcolor = require("ffi/blitbuffer").COLOR_DARK_GRAY, width = width - column,
            }
            local name_row = row("名称", value)
            table.insert(group, 2, CenterContainer:new{
                dimen = Geom:new{ w = self.width, h = name_row:getSize().h }, name_row,
            })
        end
        group:resetLayout()
    end
    dialog = Dialog:new{
        title = title,
        fields = fields,
        buttons = buttons,
        focused_field_idx = 1,
    }
    UIManager:show(dialog)
end

function M:handleConfigSave(dialog, current_conf_name, old_config, server_type, is_edit, is_current)
    local fields = dialog:getFields()
    if is_edit then table.insert(fields, 1, current_conf_name) end
    local config_name = is_edit and current_conf_name or util.trim(fields[1] or "")
    local url = util.trim(fields[2] or "")
    local description = util.trim(fields[#fields] or "")
    local user, pwd

    if server_type == 2 or server_type == 3 then
        user = util.trim(fields[3] or "")
        pwd = util.trim(fields[4] or "")
    end
    if H.is_tbl(old_config) and old_config.type and old_config.type ~= server_type then
        return MessageBox:notice("不支持修改类型")
    end
    Backend:HandleResponse(Backend:saveWebConfig(current_conf_name, {
        edit_name = config_name,
        url = url,
        desc = description,
        type = server_type,
        user = user,
        pwd = pwd,
    }), function(result)
        UIManager:close(dialog)
        if H.is_tbl(result) and result.unchanged then return end
        MessageBox:notice(is_edit and "配置更新成功" or "配置创建成功")
        if is_current and H.is_func(self.refresh_library) then
            self:refresh_library()
        end
        self:openWebConfigManager(self.refresh_library)
    end, function(err_msg)
        if not is_edit and err_msg == Backend.DUPLICATE_CONFIG_NAME then
            if dialog.focused_field_idx ~= 1 then dialog:onSwitchFocus(dialog.input_fields[1]) end
            return MessageBox:notice(err_msg)
        end
        MessageBox:error((is_edit and "更新失败：" or "创建失败："), tostring(err_msg))
    end)
end

function M:scanLanServers(dialog, address_idx)
    local Discovery = require("Legado.Helper.Discovery")
    local TaskProg = require("Legado.task.Progress")

    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        return NetworkMgr:promptWifiOn(function()
            UIManager:scheduleIn(1.0, function()
                self:scanLanServers(dialog, address_idx)
            end)
        end)
    end

    local current_url = dialog.input_fields[address_idx]:getText()
    TaskProg.loading("正在检测服务", function()
        if current_url and current_url:match("^https?://") then
            local pcall_ok, chk_ok = pcall(function()
                return Discovery:check(current_url, { timeout = 3 })
            end)
            if pcall_ok and chk_ok then
                return "current_ok"
            end
        end
        return Discovery:scanLegadoServices({ timeout = 0.4 })
    end, function(ok, result)
        if not ok then
            return MessageBox:notice("未发现阅读服务。请确认设备连接同一局域网，并已开启 Web 服务。")
        end
        if result == "current_ok" then
            return MessageBox:notice("当前服务可正常访问，无需扫描")
        end
        if type(result) ~= "table" or not result.list or #result.list == 0 then
            local scope = type(result) == "table" and result.net and result.net.cidr or nil
            return MessageBox:notice(string.format("未在 %s 发现阅读服务。请确认设备连接同一局域网，并已开启 Web 服务。",
                scope and tostring(scope) or "局域网"))
        end
        self:showScanResults(dialog, address_idx, result.list)
    end, { timeout = 45 })
end

function M:showScanResults(dialog, address_idx, results)
    local result_dialog
    local buttons = {}
    for _, addr in ipairs(results) do
        table.insert(buttons, {{ text = addr, callback = function()
            UIManager:close(result_dialog)
            dialog.input_fields[address_idx]:setText("http://" .. addr)
        end }})
    end
    table.insert(buttons, {{ text = "取消", callback = function()
        UIManager:close(result_dialog)
    end }})
    result_dialog = ButtonDialog:new{
        title = "扫描结果 · 发现服务端",
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(result_dialog)
end

return M
