local UIManager = require("ui/uimanager")
local Backend = require("Legado/Backend")
local MessageBox = require("Legado/MessageBox")
local TaskProg = require("Legado.task.Progress")
local TitleBarActions = require("Legado.Helper.TitleBarActions")
local utf8c = require("Legado.Helper.utf8proc")
local util = require("util")
local Utf8Proc = require("ffi/utf8proc")

local M = {}

local function parse_groups(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local list, seen = {}, {}
    local normalized = raw:gsub("，", ","):gsub("；", ";")
    for part in normalized:gmatch("[^,;]+") do
        local name = util.trim(part)
        if name ~= "" and not seen[name] then
            seen[name] = true
            list[#list + 1] = name
        end
    end
    return #list > 0 and { list = list, set = seen } or nil
end

local function fetch_enabled_rules()
    local shelf_id = Backend:getCurrentBookShelfId() or "default"
    local db = Backend.dbManager
    if not db or type(db.getEnabledTextTransformRules) ~= "function" then
        return { error = "本地数据库不可用" }
    end

    local ok, rules = pcall(db.getEnabledTextTransformRules, db, shelf_id)
    if not ok then return { error = tostring(rules) } end
    if type(rules) ~= "table" then return { error = "替换规则数据格式错误" } end
    return {
        rules = rules,
        dialect = Backend:_getTextTransformDialect(),
    }
end

local function rule_text(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return ""
end

local function rule_name(rule)
    local name = util.trim(rule_text(rule.name))
    return name ~= "" and name or "未命名规则"
end

local function dialect_name(dialect)
    if dialect == "reader3" then return "Reader3" end
    if dialect == "qread" then return "轻阅读" end
    return "Legado"
end

local function target_name(rule, dialect)
    if dialect == "reader3" then return "正文与标题" end
    if rule.scopeTitle == true and rule.scopeContent == true then return "正文与标题" end
    if rule.scopeTitle == true then return "标题" end
    if rule.scopeContent == true then return "正文" end
    return "未设置"
end

local function scope_name(rule, dialect)
    local scope = util.trim(rule_text(rule.scope))
    if scope ~= "" then return scope end
    if dialect == "reader3" then return "未填写（不会匹配）" end
    return "全部书籍"
end

local function is_js_replacement(replacement, dialect)
    return dialect ~= "reader3" and replacement:match("^%s*@js:") ~= nil
end

local function preview(value, max_chars)
    local limit = max_chars or 28
    local text = rule_text(value):gsub("[\r\n\t]", " ")
    local chars = util.splitToChars(text)
    if #chars > limit then return table.concat(chars, "", 1, limit) .. "…" end
    return text
end

local function show_rule(rule, dialect, list, index)
    local TextViewer = require("ui/widget/textviewer")
    local pattern, replacement = rule_text(rule.pattern), rule_text(rule.replacement)
    local group = util.trim(rule_text(rule.group or rule.groupName))
    local meta = {
        "生效目标：" .. target_name(rule, dialect),
        "匹配方式：" .. (rule.isRegex == true and "正则表达式" or "普通文字"),
    }
    if group ~= "" then meta[#meta + 1] = "分组：" .. group end

    local lines = {
        rule_name(rule),
        table.concat(meta, "  |  "),
        "",
        "── 匹配与替换 ──",
        "查找内容：",
        pattern ~= "" and pattern or "未设置匹配内容",
        "",
    }
    if replacement == "" then
        lines[#lines + 1] = "处理方式：删除匹配内容"
    else
        local js_replacement = is_js_replacement(replacement, dialect)
        lines[#lines + 1] = js_replacement and "替换方式：JavaScript" or "替换为："
        lines[#lines + 1] = "「" .. replacement .. "」"
        if js_replacement then
            lines[#lines + 1] = "（当前本地解析暂不支持 JS 替换，将跳过此规则）"
        elseif not replacement:find("%S") then
            lines[#lines + 1] = "（替换内容仅含空白字符，按原样保留）"
        end
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = "── 适用范围 ──"
    lines[#lines + 1] = "适用范围：" .. scope_name(rule, dialect)
    if dialect ~= "reader3" then
        local exclude_scope = util.trim(rule_text(rule.excludeScope))
        if exclude_scope ~= "" then
            lines[#lines + 1] = "排除范围：" .. exclude_scope
        end
    end

    local extra = {}
    if dialect ~= "reader3" and rule.isRegex == true and type(rule.timeoutMs) == "number" then
        extra[#extra + 1] = "正则超时：" .. rule.timeoutMs .. " ms"
    end
    if type(rule.orderIndex) == "number" then extra[#extra + 1] = "规则顺序：" .. rule.orderIndex end
    local rule_key = util.trim(rule_text(rule.ruleKey))
    if rule_key ~= "" then extra[#extra + 1] = "规则标识：" .. rule_key end
    if #extra > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "── 其他信息 ──"
        for _, line in ipairs(extra) do lines[#lines + 1] = line end
    end
    lines[#lines + 1] = "\n这里只查看已启用规则，不修改规则内容或生效方式。"

    local viewer
    local buttons = {{
        text = "返回列表",
        callback = function() UIManager:close(viewer) end,
    }}
    if type(list) == "table" and #list > 1 and type(index) == "number" then
        buttons[#buttons + 1] = {
            text = "上一条",
            enabled = index > 1,
            callback = function()
                UIManager:close(viewer)
                show_rule(list[index - 1].rule, dialect, list, index - 1)
            end,
        }
        buttons[#buttons + 1] = {
            text = "下一条",
            enabled = index < #list,
            callback = function()
                UIManager:close(viewer)
                show_rule(list[index + 1].rule, dialect, list, index + 1)
            end,
        }
    end
    viewer = TextViewer:new{
        title = "规则详情",
        text = table.concat(lines, "\n"),
        buttons_table = { buttons },
    }
    UIManager:show(viewer)
end

function M.showRules(rules, dialect, title)
    local Menu = require("ui/widget/menu")
    local items = {}
    local group_counts = {}
    for _, rule in ipairs(rules) do
        local pattern, replacement = rule_text(rule.pattern), rule_text(rule.replacement)
        local js_rep = is_js_replacement(replacement, dialect)
        local summary
        if replacement == "" then
            summary = "删除：" .. preview(pattern, 28)
        elseif js_rep then
            summary = preview(pattern, 16) .. " → JavaScript（暂不支持）"
        else
            summary = preview(pattern, 16) .. " → " .. (replacement:find("%S") and preview(replacement, 16) or "空白字符")
        end
        local raw_group = rule_text(rule.group or rule.groupName)
        local parsed_groups = parse_groups(raw_group)
        if parsed_groups then
            for _, g in ipairs(parsed_groups.list) do
                group_counts[g] = (group_counts[g] or 0) + 1
            end
        end
        local scope_trimmed = util.trim(rule_text(rule.scope))
        local inactive = js_rep or (dialect == "reader3" and scope_trimmed == "")
        local group_prefix = parsed_groups and ("[" .. parsed_groups.list[1] .. "] ") or ""
        local mandatory = target_name(rule, dialect) .. " · " .. (rule.isRegex == true and "正则" or "文字")
        if scope_trimmed ~= "" then mandatory = mandatory .. " · 限书" end
        local tags = { target_name(rule, dialect) }
        if rule.isRegex == true then tags[#tags + 1] = "正则" end
        tags[#tags + 1] = scope_trimmed ~= "" and "指定书籍" or (dialect == "reader3" and "未设范围" or "全部书籍")
        if parsed_groups then tags[#tags + 1] = parsed_groups.list[1] end

        local rep_display
        if replacement == "" then
            rep_display = "（删除）"
        elseif js_rep then
            rep_display = "JavaScript（暂不支持）"
        elseif not replacement:find("%S") then
            rep_display = "（空白字符）"
        else
            rep_display = preview(replacement, 32)
        end

        items[#items + 1] = {
            text = group_prefix .. rule_name(rule) .. " · " .. summary,
            mandatory = mandatory,
            dim = inactive or nil,
            rule = rule,
            _card = {
                title = rule_name(rule),
                pattern = pattern ~= "" and preview(pattern, 36) or "（空）",
                replacement = rep_display,
                tags = tags,
                dim = inactive,
            },
            _group_set = parsed_groups and parsed_groups.set or nil,
            search_text = Utf8Proc.lowercase(table.concat({
                rule_name(rule),
                pattern,
                replacement,
                rule_text(rule.scope),
                rule_text(rule.excludeScope),
                raw_group,
                rule_text(rule.ruleKey),
                target_name(rule, dialect),
            }, "\n")),
        }
    end

    local group_list = {}
    for name, count in pairs(group_counts) do
        group_list[#group_list + 1] = { name = name, count = count }
    end
    table.sort(group_list, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.name < b.name
    end)

    local menu
    local query, active_group = "", nil
    local update_actions

    local function build_subtitle(matched)
        local parts = {}
        if active_group then parts[#parts + 1] = "分组：" .. active_group end
        if query ~= "" then parts[#parts + 1] = "筛选：" .. query end
        if #parts == 0 then
            return string.format("%s · %d 条", dialect_name(dialect), #items)
        end
        return string.format("%s · %s (%d/%d)", dialect_name(dialect), table.concat(parts, " · "), matched, #items)
    end

    local function apply_filter(value, group)
        if value ~= nil then query = util.trim(value) end
        if group ~= false then active_group = group end
        local needle = Utf8Proc.lowercase(query)
        local filtered = {}
        for _, item in ipairs(items) do
            local group_ok = (active_group == nil) or (item._group_set and item._group_set[active_group] == true)
            if group_ok and (needle == "" or item.search_text:find(needle, 1, true)) then
                filtered[#filtered + 1] = item
            end
        end
        update_actions(true)
        menu:switchItemTable(nil, filtered, nil, nil, build_subtitle(#filtered))
        if #filtered == 0 then MessageBox:notice("没有匹配的规则，换个关键词试试") end
    end

    local function open_filter()
        MessageBox:input("输入名称、匹配/替换内容或范围：", function(value)
            if value ~= nil then apply_filter(value, false) end
        end, {
            title = "搜索替换规则",
            input = query,
            input_hint = "留空显示全部规则",
        })
    end

    local function open_group_picker()
        local dialog
        local entries = {{ name = nil, label = string.format("全部分组 (%d)", #items) }}
        for _, g in ipairs(group_list) do
            entries[#entries + 1] = { name = g.name, label = string.format("%s (%d)", g.name, g.count) }
        end
        local rows, row, columns = {}, nil, nil
        for _, entry in ipairs(entries) do
            local selected = entry.name == active_group
            local text = (selected and "✓ " or "") .. entry.label
            local length = utf8c.len(text)
            local count = length > 14 and 1 or (length > 7 and 2 or 4)
            if not row or columns ~= count or #row == count then
                row, columns = {}, count
                rows[#rows + 1] = row
            end
            row[#row + 1] = {
                text = text,
                font_bold = selected or nil,
                avoid_text_truncation = true,
                callback = function()
                    UIManager:close(dialog)
                    if not selected then apply_filter(nil, entry.name) end
                end,
            }
        end
        dialog = require("Legado/Helper/BottomSheetDialog"):new{
            title = "选择规则分组",
            buttons = rows,
        }
        UIManager:show(dialog)
    end

    local function refresh_rules()
        local started, err = Backend:BookSourcesAndRulesAsync(true)
        if started == true then
            MessageBox:notice("已加入规则刷新任务")
        elseif err then
            MessageBox:notice(tostring(err))
        end
    end

    update_actions = function(defer_update)
        if not menu then return end
        local has_filter = query ~= "" or active_group ~= nil
        local show_filter = #items > 10 or has_filter
        local actions = {}
        if show_filter then
            actions[#actions + 1] = {
                id = "filter",
                svg = "filter.svg",
                icon = "appbar.search",
                callback = open_filter,
            }
        end
        if has_filter then
            actions[#actions + 1] = {
                id = "clear",
                svg = "clear.svg",
                text = "清除",
                callback = function() apply_filter("", nil) end,
            }
        end
        if show_filter and #group_list > 0 then
            actions[#actions + 1] = {
                id = "group",
                svg = "group.svg",
                icon = "appbar.filebrowser",
                callback = open_group_picker,
            }
        end
        if not Backend:_isLocal() and not has_filter then
            actions[#actions + 1] = {
                id = "refresh",
                icon = "cre.render.reload",
                callback = refresh_rules,
            }
        end
        actions[#actions + 1] = {
            id = "help",
            icon = "info",
            callback = function()
                MessageBox:info("请在服务端添加、修改或删除替换规则。同步后，更改才会在本机生效。\n\n本机仅在使用 Reader3 或本地解析时应用这些规则。")
            end,
        }
        TitleBarActions.apply(menu, actions, defer_update)
    end

    local MenuClass = Menu
    if type(Menu.extend) == "function" then
        local Blitbuffer = require("ffi/blitbuffer")
        local Device = require("device")
        local Font = require("ui/font")
        local FrameContainer = require("ui/widget/container/framecontainer")
        local Geom = require("ui/geometry")
        local GestureRange = require("ui/gesturerange")
        local HorizontalGroup = require("ui/widget/horizontalgroup")
        local HorizontalSpan = require("ui/widget/horizontalspan")
        local InputContainer = require("ui/widget/container/inputcontainer")
        local Size = require("ui/size")
        local TextWidget = require("ui/widget/textwidget")
        local VerticalGroup = require("ui/widget/verticalgroup")
        local VerticalSpan = require("ui/widget/verticalspan")
        local Screen = Device.screen

        local RuleCardItem = InputContainer:extend{}
        function RuleCardItem:init()
            local card = (self.entry and self.entry._card) or {
                title = tostring(self.entry and self.entry.text or ""),
                pattern = "",
                replacement = "",
                tags = {},
            }
            local margin_h = Screen:scaleBySize(12)
            local margin_v = Screen:scaleBySize(5)
            local pad_h = Screen:scaleBySize(14)
            local pad_v = Screen:scaleBySize(10)
            local card_w = self.dimen.w - 2 * margin_h
            local inner_w = math.max(1, card_w - 2 * pad_h - 2 * Size.border.thin)
            local fg = card.dim and Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_BLACK
            local sub_fg = Blitbuffer.COLOR_DARK_GRAY

            local status_badge = FrameContainer:new{
                bordersize = 1,
                color = card.dim and Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_BLACK,
                radius = Screen:scaleBySize(6),
                padding_left = Screen:scaleBySize(8),
                padding_right = Screen:scaleBySize(8),
                padding_top = Screen:scaleBySize(2),
                padding_bottom = Screen:scaleBySize(2),
                TextWidget:new{
                    text = card.dim and "未生效" or "已启用",
                    face = Font:getFace("cfont", 13),
                    fgcolor = fg,
                },
            }
            local status_w = status_badge:getSize().w
            local title_gap = Screen:scaleBySize(8)
            local title_w = TextWidget:new{
                text = card.title,
                face = Font:getFace("cfont", 20),
                bold = true,
                fgcolor = fg,
                max_width = math.max(1, inner_w - status_w - title_gap),
            }
            local title_row = HorizontalGroup:new{
                title_w,
                HorizontalSpan:new{ width = math.max(title_gap, inner_w - title_w:getWidth() - status_w) },
                status_badge,
            }
            local function kv_line(k, v)
                local kw = TextWidget:new{
                    text = k .. "  ",
                    face = Font:getFace("cfont", 15),
                    fgcolor = sub_fg,
                }
                local vw = TextWidget:new{
                    text = v,
                    face = Font:getFace("cfont", 15),
                    fgcolor = fg,
                    max_width = math.max(1, inner_w - kw:getWidth()),
                }
                return HorizontalGroup:new{ kw, vw }
            end

            local tag_row = HorizontalGroup:new{}
            local used_w = 0
            local tag_gap = Screen:scaleBySize(6)
            for _, tag in ipairs(card.tags or {}) do
                local badge = FrameContainer:new{
                    bordersize = 1,
                    color = Blitbuffer.COLOR_GRAY,
                    radius = Screen:scaleBySize(6),
                    padding_left = Screen:scaleBySize(8),
                    padding_right = Screen:scaleBySize(8),
                    padding_top = Screen:scaleBySize(2),
                    padding_bottom = Screen:scaleBySize(2),
                    TextWidget:new{
                        text = tag,
                        face = Font:getFace("cfont", 13),
                        fgcolor = fg,
                        max_width = math.max(1, inner_w - Screen:scaleBySize(18)),
                    },
                }
                local bw = badge:getSize().w
                if used_w > 0 and used_w + tag_gap + bw > inner_w then
                    badge:free()
                    break
                end
                if used_w > 0 then
                    tag_row[#tag_row + 1] = HorizontalSpan:new{ width = tag_gap }
                    used_w = used_w + tag_gap
                end
                tag_row[#tag_row + 1] = badge
                used_w = used_w + bw
            end

            local body = VerticalGroup:new{
                align = "left",
                title_row,
                VerticalSpan:new{ width = Screen:scaleBySize(4) },
                kv_line("原文为", card.pattern),
                VerticalSpan:new{ width = Screen:scaleBySize(2) },
                kv_line("替换为", card.replacement),
                VerticalSpan:new{ width = Screen:scaleBySize(6) },
                tag_row,
            }
            self._card_frame = FrameContainer:new{
                width = card_w,
                bordersize = Size.border.thin,
                color = Blitbuffer.COLOR_GRAY,
                radius = Screen:scaleBySize(10),
                background = Blitbuffer.COLOR_WHITE,
                padding_left = pad_h,
                padding_right = pad_h,
                padding_top = pad_v,
                padding_bottom = pad_v,
                body,
            }
            self[1] = FrameContainer:new{
                bordersize = 0,
                padding_left = margin_h,
                padding_right = margin_h,
                padding_top = margin_v,
                padding_bottom = margin_v,
                self._card_frame,
            }
            self.dimen = self[1]:getSize()
            self.ges_events.TapSelect = {
                GestureRange:new{ ges = "tap", range = self.dimen },
            }
        end
        function RuleCardItem:onTapSelect()
            self.menu:onMenuSelect(self.entry)
            return true
        end
        function RuleCardItem:setFocused(focused)
            local frame = self._card_frame
            local border = focused and Size.border.thick or Size.border.thin
            local delta = frame.bordersize - border
            frame.padding_left = frame.padding_left + delta
            frame.padding_right = frame.padding_right + delta
            frame.padding_top = frame.padding_top + delta
            frame.padding_bottom = frame.padding_bottom + delta
            frame.bordersize = border
            frame.color = focused and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY
            return true
        end
        function RuleCardItem:onFocus()
            return self:setFocused(true)
        end
        function RuleCardItem:onUnfocus()
            return self:setFocused(false)
        end

        MenuClass = Menu:extend{}
        function MenuClass:_recalculateDimen()
            local page = self.page
            Menu._recalculateDimen(self)
            if #self.item_table == 0 then return end
            local sample = RuleCardItem:new{
                entry = self.item_table[1],
                menu = self,
                dimen = self.item_dimen:copy(),
            }
            local card_h = sample:getSize().h
            sample:free()
            self.perpage = math.max(1, math.floor(self.available_height / card_h))
            self.item_dimen = Geom:new{ w = self.inner_dimen.w, h = card_h }
            self.page_num = self:getPageNumber(#self.item_table)
            self.page = math.min(page, self.page_num)
        end
        function MenuClass:updateItems(select_number, no_recalculate_dimen)
            if not no_recalculate_dimen then self:_recalculateDimen() end
            self.item_group:clear()
            self.layout = {}
            self.page_info:resetLayout()
            self.return_button:resetLayout()
            self.content_group:resetLayout()
            local idx_offset = ((self.page or 1) - 1) * self.perpage
            for c = 1, self.perpage do
                local entry = self.item_table[idx_offset + c]
                if not entry then break end
                local card = RuleCardItem:new{
                    entry = entry,
                    menu = self,
                    dimen = self.item_dimen:copy(),
                }
                table.insert(self.item_group, card)
                table.insert(self.layout, { card })
            end
            self:updatePageInfo(select_number)
            self:mergeTitleBarIntoLayout()
            UIManager:setDirty(self.show_parent or self, function() return "ui", self.dimen end)
        end
    end

    menu = MenuClass:new{
        title = title or "替换规则",
        subtitle = build_subtitle(#items),
        item_table = items,
        is_borderless = true,
        covers_fullscreen = true,
        onMenuSelect = function(menu_self, item)
            local list = menu_self.item_table or items
            local idx
            for i, it in ipairs(list) do
                if it == item then idx = i; break end
            end
            show_rule(item.rule, dialect, list, idx)
            return true
        end,
        close_callback = function() UIManager:close(menu) end,
    }
    local DPadFocus = require("Legado.Helper.DPadFocus")
    DPadFocus.bindMenuToggle(menu)
    DPadFocus.bindBackClearFilter(menu, function()
        return query ~= "" or active_group ~= nil
    end, function()
        apply_filter("", nil)
    end)
    DPadFocus.bindKeyboard(menu, "OpenRuleFilter", { { "/" } }, open_filter)
    update_actions()
    UIManager:show(menu)
end

function M.show()
    Backend:closeDbManager()
    TaskProg.loading("正在读取本地替换规则...", fetch_enabled_rules, function(ok, result)
        if not ok then
            return MessageBox:error("读取替换规则失败: " .. tostring(result or "未知错误"))
        end
        if type(result) ~= "table" then
            return MessageBox:error("替换规则数据格式错误")
        end
        if result.error then
            return MessageBox:error("读取替换规则失败: " .. result.error)
        end
        if type(result.rules) ~= "table" or #result.rules == 0 then
            return MessageBox:notice("本地数据库中暂无已启用替换规则")
        end
        M.showRules(result.rules, result.dialect)
    end)
end

return M
