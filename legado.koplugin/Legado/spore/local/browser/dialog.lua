local UIManager = require("ui/uimanager")
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local TitleBar = require("ui/widget/titlebar")
local InputDialog = require("ui/widget/inputdialog")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local MessageBox = require("Legado/MessageBox")
local Device = require("device")
local Screen = Device.screen
local Size = require("ui/size")
local TitleBarActions = require("Legado.Helper.TitleBarActions")
local FocusManager = require("ui/widget/focusmanager")
local M = FocusManager:extend{modal = true}

local ACTION_CSS = [[
img { display: block; }
.legado-input, .legado-click {
    display: block;
    border: 1px solid #666;
    padding: 0.45em 0.6em;
    margin: 0.35em 0;
    text-decoration: underline;
}
]]
local DISPLAY_CSS = [[
* { color: #000 !important; background-color: transparent !important;
    font-size: inherit !important; }
body { color: #000 !important; background-color: #fff !important;
    margin: 0; padding: 0; font-size: %dpx !important; line-height: 1.3; }
h1 { font-size: 1.2em !important; margin: 0.4em 0 !important; }
h2, h3 { font-size: 1.1em !important; margin: 0.35em 0 !important; }
small { font-size: 0.85em !important; }
svg { width: 1em !important; height: 1em !important; }
img { max-width: 100%%; height: auto !important; }
a { text-decoration: underline !important; }
.legado-input, .legado-click {
    padding: 0.3em 0.45em !important; margin: 0.2em 0 !important;
}
]]

function M:init()
    local next_snapshot = self.snapshot
    self.revision, self.actions, self.pending = next_snapshot.revision, {}, false
    for _, action in ipairs(next_snapshot.actions) do self.actions[action.uri] = action end
    self.width = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.95)
    local pad = Size.padding.default
    local inset = pad + Size.border.window
    self.content_width = self.width - 2 * inset
    self.title_bar = TitleBar:new{
        width = self.content_width, title = next_snapshot.title or "网页交互", align = "left", show_parent = self,
        right_icon = "close", right_icon_tap_callback = function() self:finish("cancel") end, right_icon_allow_flash = false,
    }
    TitleBarActions.apply(self, {{icon = "check", callback = function() self:finish("finish") end}})
    self.available_height = Screen:getHeight() - self.title_bar:getSize().h - 2 * inset - Screen:scaleBySize(16)
    if Device:hasKeys() then
        self.key_events.Close = {{Device.input.group.Back}}
        self.key_events.Press = {{"Press"}, {"Enter"}}
        self.layout = self.title_bar:generateHorizontalLayout()
        if Device:hasDPad() then self:moveFocusTo(1, 1) end
    end
    if Device:isTouchDevice() then
        self.ges_events.TapOutside = {require("ui/gesturerange"):new{ges = "tap", range = Screen:getSize()}}
    end
    self.content = ScrollHtmlWidget:new{
        html_body = next_snapshot.html,
        css = ACTION_CSS .. "\n" .. (next_snapshot.css or "") .. "\n"
            .. string.format(DISPLAY_CSS, Screen:scaleBySize(20)),
        is_xhtml = false,
        width = self.content_width,
        height = math.max(1, math.min(math.floor(Screen:getHeight() * 0.75), self.available_height)),
        default_font_size = Screen:scaleBySize(20),
        dialog = self,
        parent = self,
        not_focusable = true,
        html_link_tapped_callback = function(link) self:activate(link) end,
        html_resource_directory = next_snapshot.resource_directory,
    }
    self.content.htmlbox_widget.onTapText = function(box, _, gesture)
        local pos = box:getPosFromAbsPos(gesture.pos)
        local link = pos and box:getLinkByPosition(pos)
        if link and self.actions[link.uri] then self:activate(link); return true end
    end
    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE, padding = Size.padding.default,
        bordersize = Size.border.window, margin = 0,
        VerticalGroup:new{align = "left", self.title_bar, self.content},
    }
    self[1] = CenterContainer:new{dimen = Screen:getSize(), self.frame}
end

function M:onTapOutside(_, ges)
    if ges.pos:notIntersectWith(self.frame.dimen) then return self:onClose() end
end
function M:onClose() self:finish("cancel"); return true end
function M:visibleActions()
    local box = self.content.htmlbox_widget
    local page = box.document:openPage(box.page_number)
    local links = {}
    for _, link in ipairs(page:getPageLinks()) do
        if self.actions[link.uri] then links[#links + 1] = link end
    end
    page:close()
    table.sort(links, function(a, b)
        if a.y0 ~= b.y0 then return a.y0 < b.y0 end
        return a.x0 < b.x0
    end)
    return links
end

function M:focusLink(links, index)
    if not links[index] then return false end
    self:getFocusItem():onUnfocus()
    self.link_page = self.content.htmlbox_widget.page_number
    self.link_focus = {index = index, link = links[index]}
    return true
end

function M:onFocusMove(args)
    local box = self.content.htmlbox_widget
    local active = self.link_page == box.page_number and self.link_focus
    if args[2] ~= 0 or active then
        local links = self:visibleActions()
        local step = args[2] ~= 0 and args[2] or args[1]
        local i = active and active.index or (step > 0 and 0 or #links + 1)
        if self:focusLink(links, i + step) then
            UIManager:setDirty(self, "fast")
            return true
        elseif self.link_focus then
            self.link_focus = nil
            self:getFocusItem():onFocus()
            UIManager:setDirty(self, "fast")
            return true
        end
    end
    self.link_focus = nil
    return FocusManager.onFocusMove(self, args)
end

function M:paintTo(bb, x, y)
    FocusManager.paintTo(self, bb, x, y)
    local box = self.content.htmlbox_widget
    if self.link_focus and self.link_page == box.page_number then
        local r = self.link_focus.link
        bb:paintBorder(box.dimen.x + math.floor(r.x0), box.dimen.y + math.floor(r.y0),
            math.max(1, math.ceil(r.x1 - r.x0)), math.max(1, math.ceil(r.y1 - r.y0)), Size.line.medium)
    end
end

function M:onPress()
    if self.link_focus and self.link_page == self.content.htmlbox_widget.page_number then
        self:activate(self.link_focus.link)
    else
        self:getFocusItem():onTapSelect()
    end
    return true
end
function M:onShow() UIManager:setDirty(self, function() return "ui", self.frame.dimen end) end
function M:onCloseWidget() UIManager:setDirty(nil, "ui", self.frame.dimen) end

function M:activate(link)
    local action = self.actions[link.uri]
    if self.closed or self.editor or not action then return end
    if action.kind == "click" then
        self.actions, self.pending = {}, true
        MessageBox:notice("已点击，正在处理")
        self.emit({kind = "click", revision = self.revision, uri = action.uri})
        return
    end
    if action.kind ~= "input" then return end
    local opened_revision = self.revision
    local input
    input = InputDialog:new{
        title = action.label or (action.password and "输入密码" or "输入内容"),
        input_hint = action.hint,
        input = action.value or "",
        text_type = action.password and "password" or nil,
        allow_newline = action.multiline == true,
        use_available_height = action.multiline == true,
        buttons = {{
            {text = "取消", callback = function()
                if self.editor == input then self:closeEditor() end
            end},
            {text = "确认", callback = function()
                if self.closed or self.editor ~= input or opened_revision ~= self.revision then return end
                local value = input:getInputText()
                if action.inputType == "color" and not value:match("^#%x%x%x%x%x%x$") then
                    MessageBox:notice("请输入六位颜色代码，如 #aabbcc")
                    return
                end
                self:closeEditor()
                self.actions, self.pending = {}, true
                MessageBox:notice("输入已提交，正在处理")
                self.emit({kind = "input", revision = self.revision, uri = action.uri, value = value})
            end},
        }},
    }
    self.editor = input
    UIManager:show(input)
    input:onShowKeyboard()
end

function M:closeEditor()
    if self.editor then UIManager:close(self.editor); self.editor = nil end
end

function M:close()
    if self.closed then return end
    self.closed = true
    self:closeEditor()
    UIManager:close(self)
end

function M:finish(kind)
    if self.closed or (kind == "finish" and self.pending) then return end
    self:close()
    self.emit({kind = kind, revision = self.revision})
end

function M:update(snapshot)
    if self.closed or snapshot.revision <= self.revision then return false end
    local box = self.content.htmlbox_widget
    local active = self.link_page == box.page_number and self.link_focus
    local ratio = box.page_count > 1 and (box.page_number - 1) / box.page_count or 0
    self:closeEditor()
    if self.pending then MessageBox:notice("操作已处理，页面已更新") end
    self[1]:free()
    self.snapshot, self.link_focus = snapshot, nil
    self:init()
    if ratio > 0 then self.content:scrollToRatio(ratio) end
    if Device:hasDPad() then
        local links = self:visibleActions()
        self:focusLink(links, math.min(active and active.index or 1, #links))
    end
    UIManager:setDirty("all", "ui")
    if (snapshot.image_failures or 0) > 0 then MessageBox:notice("部分图片加载失败，请重试") end
    return true
end

function M.show(snapshot, emit)
    local dialog = M:new{snapshot = snapshot, emit = emit}
    if Device:hasDPad() then dialog:focusLink(dialog:visibleActions(), 1) end
    UIManager:show(dialog)
    if (snapshot.image_failures or 0) > 0 then MessageBox:notice("部分图片加载失败，请重试") end
    return dialog
end

return M
