local M = {}

function M.show(ratio, default_ratio, save)
    local UI = require("ui/uimanager")
    local Device = require("device")
    local default_percent = math.floor(default_ratio * 100 + 0.5)
    local function fallback(reason, notice)
        require("logger").info("[TocWidthPreview] 使用数字框:", reason)
        UI:show(require("ui/widget/spinwidget"):new{
            value = math.floor(ratio * 100 + 0.5),
            default_value = default_percent,
            unit = "%",
            value_min = 40,
            value_max = 100,
            value_step = 1,
            value_hold_step = 5,
            cancel_text = "取消",
            ok_text = "确定",
            ok_always_enabled = true,
            title_text = "侧边栏目录宽度比（%）",
            info_text = "宽度可选40～100, 仅作用于阅读时侧边目录.\n(点击中间数字可直接输入)",
            callback = function(spin)
                if spin.value == default_percent then save(nil) else save(spin.value / 100) end
            end,
        })
        if notice then require("Legado/MessageBox"):notice(notice) end
    end
    if not Device:isTouchDevice() and not Device:hasDPad() then return fallback("宿主报告为非触屏设备") end
    local Dialog = require("ui/widget/buttondialog")
    if not Dialog.addWidget then return fallback("ButtonDialog 缺少 addWidget", "使用数字调节框。升级 KOReader 可使用滑块预览。") end
    local ok, Bar = pcall(require, "ui/widget/horizontalscrollbar")
    if not ok then return fallback(Bar) end

    local Screen = Device.screen
    local Size = require("ui/size")
    local fold = Screen:scaleBySize(12)
    local black = require("ffi/blitbuffer").COLOR_BLACK
    local percent = math.floor(ratio * 100 + 0.5)
    local label = require("ui/widget/textwidget"):new{ face = require("ui/font"):getFace("cfont"), text = string.format("%d%%", percent) }
    local dialog, bar, use_default
    local function update(value, reset)
        use_default = reset
        if value == percent then return end
        local old_edge = math.floor(Screen:getWidth() * (percent / 100))
        percent = value
        label:setText(string.format("%d%%", value))
        local low = (value - 40) / 60 * 0.94
        bar:set(low, low + 0.06)
        local edge = math.floor(Screen:getWidth() * (percent / 100))
        local strip = require("ui/geometry"):new{
            x = math.min(old_edge, edge) - fold, y = 0,
            w = math.abs(edge - old_edge) + fold, h = Screen:getHeight(),
        }
        UI:setDirty("all", "fast", strip)
        if dialog.movable.dimen then UI:setDirty(dialog, "fast", dialog.movable.dimen) end
    end
    dialog = Dialog:new{ title = "侧边栏目录宽度", title_align = "center", buttons = {{
        { text = "取消", callback = function() UI:close(dialog) end },
        { text = "默认", callback = function() update(default_percent, true) end },
        { text = "确定", callback = function()
            UI:close(dialog)
            if use_default then save(nil) else save(percent / 100) end
        end },
    }} }
    local low = (percent - 40) / 60 * 0.94
    bar = Bar:new{ width = math.floor(dialog:getAddedWidgetAvailableWidth() * 0.94), height = Size.padding.large * 2,
        low = low, high = low + 0.06, scroll_callback = function(position)
            update(40 + math.floor(math.max(0, math.min(1, position)) * 60 + 0.5))
        end }
    local row = require("ui/widget/container/framecontainer"):new{
        focusable = true, focus_inner_border = true, bordersize = 0,
        require("ui/widget/verticalgroup"):new{ align = "center", label, bar },
    }
    dialog:addWidget(row)
    if dialog.movable then dialog.movable.ges_events = {} end
    if Device:hasDPad() then row:onFocus() end
    function dialog:onFocusMove(args)
        if args[1] ~= 0 and self:getFocusItem() == row then
            local dx = require("ui/bidi").mirroredUILayout() and -args[1] or args[1]
            update(math.max(40, math.min(100, percent + dx)))
            return true
        end
        return Dialog.onFocusMove(self, args)
    end
    function dialog:paintTo(bb, x, y)
        local edge = math.floor(Screen:getWidth() * (percent / 100))
        local left, stroke = edge - fold, Size.line.medium
        for dy = 0, fold - 1 do
            bb:paintRect(left + dy, dy, math.min(stroke, fold - dy), 1, black)
        end
        bb:paintRect(left, 0, stroke, fold, black)
        bb:paintRect(left, fold - stroke, fold, stroke, black)
        bb:paintRect(edge - stroke, fold, stroke, Screen:getHeight() - fold, black)
        Dialog.paintTo(self, bb, x, y)
    end
    function dialog:onCloseWidget()
        Dialog.onCloseWidget(self)
        UI:setDirty("all", "ui")
    end
    UI:show(dialog)
    UI:setDirty("all", "ui")
end

return M
