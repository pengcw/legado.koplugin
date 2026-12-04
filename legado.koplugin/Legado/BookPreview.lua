local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Screen = Device.screen

local Backend = require("Legado/Backend")
local ContentParser = require("Legado/ContentParser")
local H = require("Legado/Helper")
local MessageBox = require("Legado/MessageBox")
local TaskProg = require("Legado.task.Progress")
local TocMenu = require("Legado.Helper.TocMenu")
local DPadFocus = require("Legado.Helper.DPadFocus")

local EmbeddedTocMenu = TocMenu:extend{
    name = "temp_embedded_toc",
    no_title = true,
    is_popout = false,
    covers_fullscreen = false,
    is_borderless = true,
    temp_chapters = nil,
    get_current_index = nil,
    on_chapter_choice = nil,
}

local unfocus_manager = DPadFocus.unfocusManager

function EmbeddedTocMenu:registerKeyEvents()
    self.key_events = {}
end

function EmbeddedTocMenu:onClose()
    return false
end

function EmbeddedTocMenu:init()
    Menu.init(self)
    self:initButtons()
    self:renderChapters(self.temp_chapters)
end

function EmbeddedTocMenu:getHighlightedChapterIndex()
    if H.is_func(self.get_current_index) then
        return self.get_current_index()
    end
    return nil
end

function EmbeddedTocMenu:onMenuChoice(item)
    if not item or item.isVolume or item.chapters_index == nil then
        return true
    end
    if H.is_func(self.on_chapter_choice) then
        self.on_chapter_choice(item.chapter or item)
    end
    return true
end

function EmbeddedTocMenu:syncToCurrentChapter(chapters)
    if not (H.is_tbl(chapters) and #chapters > 0) then
        self:renderChapters(chapters, { no_recalculate_dimen = true })
        return
    end
    self.raw_toc = self:generateRawToc(chapters)
    self.expanded_nodes = self.expanded_nodes or {}
    self:ensureChapterExpanded(self.raw_toc)
    self.item_table = self:buildVisibleItems()
    self.multilines_show_more_text = false
    self.items_per_page = nil
    self.single_line = true

    local highlighted_idx = self:getHighlightedChapterIndex()
    local target_v_idx = nil
    if highlighted_idx ~= nil then
        for i, item in ipairs(self.item_table) do
            if not item.isVolume and item.chapters_index == highlighted_idx then
                target_v_idx = i
                break
            end
        end
    end
    Menu.updateItems(self, target_v_idx, true)
end

local function normalize_chapters(raw_list, bookinfo)
    local chapters = {}
    for i, raw in ipairs(raw_list or {}) do
        local idx = tonumber(raw.index or raw.chapters_index) or (i - 1)
        chapters[i] = {
            chapters_index = idx,
            index = idx,
            title = raw.title or raw.name or ("第" .. tostring(idx + 1) .. "章"),
            url = raw.url or raw.chapterUrl,
            chapterUrl = raw.chapterUrl or raw.url,
            isVolume = raw.isVolume == true,
            isVip = raw.isVip,
            isPay = raw.isPay,
            variable = raw.variable,
            bookUrl = raw.bookUrl or bookinfo.bookUrl,
            origin = raw.origin or bookinfo.origin,
            name = bookinfo.name,
            bookVariable = bookinfo.variable,
        }
    end
    return chapters
end

local function find_adjacent_chapter_pos(chapters, current_pos, step)
    local pos = (current_pos or 0) + step
    while pos >= 1 and pos <= #chapters do
        if chapters[pos] and chapters[pos].isVolume ~= true then
            return pos
        end
        pos = pos + step
    end
    return nil
end

local function find_chapter_pos(chapters, target)
    for i, ch in ipairs(chapters) do
        if ch == target or (target.chapters_index ~= nil and ch.chapters_index == target.chapters_index and not ch.isVolume) then
            return i
        end
    end
    return nil
end

local function format_preview_content(raw_content, bookinfo)
    local text = type(raw_content) == "string" and raw_content or tostring(raw_content or "")
    if text == "" then
        return "（本章正文为空）"
    end

    local content_type = ContentParser.get_content_type(text)
    if content_type == 4 then
        return "（本章为 EPUB/XHTML 章节，预览模式暂不加载排版文件，请点击下方「加入书架」后阅读）"
    end

    local cleaned, img_count = text:gsub("<[iI][mM][gG][^>]*>", "[插图]")
    if content_type == 2 or (img_count > 0 and bookinfo and tonumber(bookinfo.type) == 64) then
        return string.format("（本章为漫画/图片章，共 %d 张图片。预览模式暂不加载图片，请点击下方「加入书架」后阅读）", img_count)
    end
    return cleaned
end

local function is_book_in_shelf(bookinfo)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl) and bookinfo.bookUrl ~= "") then
        return false
    end
    local ok, exists = pcall(Backend.isBookInShelf, Backend, bookinfo.bookUrl)
    return ok and exists == true
end

local function needs_remote_temp_session(bookinfo)
    if not Backend:_isLegadoApp() then
        return false
    end
    local api = Backend.apiClient
    if not (api and H.is_func(api.saveBook) and H.is_func(api.deleteBook)) then
        return false
    end
    return not is_book_in_shelf(bookinfo)
end

local function calc_toc_width(screen_w, screen_h)
    local ratio
    if screen_w > screen_h then
        ratio = 0.28
    elseif screen_h >= screen_w * 1.6 then
        ratio = 0.36
    else
        ratio = 0.32
    end
    local min_w = Screen:scaleBySize(160)
    local max_w = math.min(Screen:scaleBySize(360), math.floor(screen_w * 0.42))
    local w = math.floor(screen_w * ratio)
    return math.max(min_w, math.min(w, max_w))
end

local BookPreviewWidget = InputContainer:extend{
    covers_fullscreen = true,
    bookinfo = nil,
    chapters = nil,
    action_text = "加入书架",
    on_add_to_shelf = nil,
    on_cleanup = nil,
}

function BookPreviewWidget:init()
    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.toc_visible = true
    self._toc_dirty = false
    self._auto_hid_toc = false
    self.current_pos = nil
    self.current_text = ""
    self._load_seq = 0

    if Device:hasKeys() then
        local Input = Device.input
        self.key_events.ClosePreview = { { Input.group.Back } }
        self.key_events.ScrollDown = { { Input.group.PgFwd } }
        self.key_events.ScrollUp = { { Input.group.PgBack } }
        self.key_events.ShowActionsMenu = { { "Menu" } }
    end
    if Device:hasDPad() then
        self.key_events.FocusUp = { { "Up" } }
        self.key_events.FocusDown = { { "Down" } }
        self.key_events.FocusLeft = { { "Left" } }
        self.key_events.FocusRight = { { "Right" } }
        self.key_events.FocusPress = { { "Press" } }
        self.key_events.ShowFullChapterTitle = {
            { "ScreenKB", "Press" },
            { "ContextMenu" },
            { "Shift", "Press" },
            { "Shift", "Right" },
        }
    end
    if Device:hasKeyboard() then
        self.key_events.ToggleToc = { { "m" } }
        self.key_events.AddToShelf = { { "a" } }
        self.key_events.NextChapter = { { "n" }, { "Shift", { "LPgFwd", "RPgFwd" } } }
        self.key_events.PrevChapter = { { "p" }, { "Shift", { "LPgBack", "RPgBack" } } }
        if self.key_events.ShowFullChapterTitle then
            table.insert(self.key_events.ShowFullChapterTitle, { "i" })
        else
            self.key_events.ShowFullChapterTitle = { { "i" } }
        end
    end

    self.title_bar = TitleBar:new{
        width = self.screen_w,
        title = self.bookinfo.name or "预览",
        title_shrink_font_to_fit = true,
        left_icon = "appbar.menu",
        left_icon_tap_callback = function()
            self:toggleToc()
        end,
        close_callback = function()
            self:onClose()
        end,
        show_parent = self,
    }

    local row = {
        {
            text = "上一章",
            callback = function()
                local prev_pos = find_adjacent_chapter_pos(self.chapters, self.current_pos or 1, -1)
                if prev_pos then
                    self:loadChapterAt(prev_pos)
                else
                    MessageBox:notice("已经是第一章")
                end
            end,
        },
        {
            text = "下一章",
            callback = function()
                local next_pos = find_adjacent_chapter_pos(self.chapters, self.current_pos or 0, 1)
                if next_pos then
                    self:loadChapterAt(next_pos)
                else
                    MessageBox:notice("已经是最后一章")
                end
            end,
        },
    }
    if H.is_func(self.on_add_to_shelf) then
        table.insert(row, {
            text = self.action_text or "加入书架",
            callback = function()
                self.on_add_to_shelf()
            end,
        })
    end
    self.button_table = ButtonTable:new{
        width = self.screen_w,
        buttons = { row },
        show_parent = self,
    }
    DPadFocus.disableEmbedded(self.button_table, self:getBottomButtons())

    local sep_h = Size.line.thin
    self.body_h = math.max(100, self.screen_h - self.title_bar:getHeight() - self.button_table:getSize().h - sep_h)
    self.toc_w = calc_toc_width(self.screen_w, self.screen_h)

    local items_per_page, items_font_size, items_with_dots = TocMenu.getTocSettings()
    self.toc_menu = EmbeddedTocMenu:new{
        width = self.toc_w,
        height = self.body_h,
        show_parent = self,
        temp_chapters = self.chapters,
        with_dots = items_with_dots,
        items_per_page = items_per_page,
        items_font_size = items_font_size,
        get_current_index = function()
            local ch = self.current_pos and self.chapters[self.current_pos]
            return ch and ch.chapters_index or nil
        end,
        on_chapter_choice = function(ch)
            local pos = find_chapter_pos(self.chapters, ch)
            if pos then
                self:loadChapterAt(pos)
            end
        end,
    }

    self:rebuildLayout("正在加载首章...")

    local first_pos = find_adjacent_chapter_pos(self.chapters, 0, 1)
    if first_pos then
        self:loadChapterAt(first_pos)
    else
        self:rebuildLayout("（目录中没有可预览的正文章节）")
    end
end

function BookPreviewWidget:rebuildLayout(text)
    if text ~= nil then
        self.current_text = text
    end
    if self.scroll_text and self.scroll_text.free then
        pcall(self.scroll_text.free, self.scroll_text)
    end

    local sep_w = Size.line.thin
    local content_w = self.toc_visible and (self.screen_w - self.toc_w - sep_w) or self.screen_w
    local pad = (content_w < Screen:scaleBySize(360)) and Size.padding.default or Size.padding.large

    self.scroll_text = ScrollTextWidget:new{
        text = self.current_text,
        face = Font:getFace("smallffont"),
        width = math.max(80, content_w - pad * 2),
        height = math.max(80, self.body_h - pad * 2),
        dialog = self,
        alignment = "left",
        justified = true,
    }
    local content_frame = FrameContainer:new{
        dimen = Geom:new{ w = content_w, h = self.body_h },
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = pad,
        self.scroll_text,
    }

    local middle
    if self.toc_visible then
        middle = HorizontalGroup:new{
            align = "top",
            self.toc_menu,
            LineWidget:new{
                dimen = Geom:new{ w = sep_w, h = self.body_h },
                background = Blitbuffer.COLOR_GRAY,
            },
            content_frame,
        }
    else
        middle = content_frame
    end

    self[1] = FrameContainer:new{
        dimen = Geom:new{ w = self.screen_w, h = self.screen_h },
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        VerticalGroup:new{
            align = "left",
            self.title_bar,
            middle,
            LineWidget:new{
                dimen = Geom:new{ w = self.screen_w, h = Size.line.thin },
                background = Blitbuffer.COLOR_GRAY,
            },
            self.button_table,
        },
    }
    UIManager:setDirty(self, "ui")
end

function BookPreviewWidget:syncTocToCurrentChapter()
    if not self.toc_menu then return end
    if not self.toc_visible then
        self._toc_dirty = true
        return
    end
    self._toc_dirty = false
    self.toc_menu:syncToCurrentChapter(self.chapters)
    if self._btn_focus_idx then
        unfocus_manager(self.toc_menu)
    end
end

function BookPreviewWidget:toggleToc()
    self._auto_hid_toc = false
    self.toc_visible = not self.toc_visible
    if not self.toc_visible then
        self:clearBottomButtonFocus()
    else
        if self._btn_focus_idx then
            local btns = self:getBottomButtons()
            local cur = btns[self._btn_focus_idx]
            if cur and cur.onUnfocus then pcall(cur.onUnfocus, cur) end
            self._btn_focus_idx = nil
        end
        if self._toc_dirty then
            self:syncTocToCurrentChapter()
        elseif self.toc_menu and self.toc_menu.refocusWidget then
            pcall(self.toc_menu.refocusWidget, self.toc_menu)
        end
    end
    self:rebuildLayout()
end

function BookPreviewWidget:goPrevChapter()
    local prev_pos = find_adjacent_chapter_pos(self.chapters, self.current_pos or 1, -1)
    if prev_pos then
        self:loadChapterAt(prev_pos)
    else
        MessageBox:notice("已经是第一章")
    end
end

function BookPreviewWidget:goNextChapter()
    local next_pos = find_adjacent_chapter_pos(self.chapters, self.current_pos or 0, 1)
    if next_pos then
        self:loadChapterAt(next_pos)
    else
        MessageBox:notice("已经是最后一章")
    end
end

function BookPreviewWidget:onScrollDown()
    if self.scroll_text and self.scroll_text.scrollDown then
        self.scroll_text:scrollDown()
    end
    return true
end

function BookPreviewWidget:onScrollUp()
    if self.scroll_text and self.scroll_text.scrollUp then
        self.scroll_text:scrollUp()
    end
    return true
end

function BookPreviewWidget:getBottomButtons()
    return (self.button_table and self.button_table.layout and self.button_table.layout[1]) or {}
end

function BookPreviewWidget:clearBottomButtonFocus()
    if not self._btn_focus_idx then return end
    local btns = self:getBottomButtons()
    local cur = btns[self._btn_focus_idx]
    if cur and cur.onUnfocus then cur:onUnfocus() end
    self._btn_focus_idx = nil
    if self._auto_hid_toc then
        self._auto_hid_toc = false
        self.toc_visible = true
        if self._toc_dirty then
            self:syncTocToCurrentChapter()
        elseif self.toc_menu and self.toc_menu.refocusWidget then
            pcall(self.toc_menu.refocusWidget, self.toc_menu)
        end
        self:rebuildLayout()
        return
    end
    if self.toc_visible and self.toc_menu and self.toc_menu.refocusWidget then
        pcall(self.toc_menu.refocusWidget, self.toc_menu)
    end
    UIManager:setDirty(self, "ui")
end

function BookPreviewWidget:focusBottomButton(idx)
    local btns = self:getBottomButtons()
    if #btns == 0 then return false end
    local next_idx = math.max(1, math.min(idx, #btns))
    local auto_hide = false
    if not self._btn_focus_idx and self.toc_visible and self.toc_menu then
        unfocus_manager(self.toc_menu)
        self.toc_visible = false
        self._auto_hid_toc = true
        auto_hide = true
    end
    if self._btn_focus_idx and btns[self._btn_focus_idx] and btns[self._btn_focus_idx].onUnfocus then
        btns[self._btn_focus_idx]:onUnfocus()
    end
    self._btn_focus_idx = next_idx
    if btns[next_idx] and btns[next_idx].onFocus then
        btns[next_idx]:onFocus()
    end
    if auto_hide then
        self:rebuildLayout()
    else
        UIManager:setDirty(self, "ui")
    end
    return true
end

function BookPreviewWidget:onFocusUp()
    if self._btn_focus_idx then
        self:clearBottomButtonFocus()
        return true
    end
    if self.toc_visible and self.toc_menu then
        return self.toc_menu:onFocusMove({ 0, -1 })
    end
    return self:onScrollUp()
end

function BookPreviewWidget:onFocusDown()
    if self._btn_focus_idx then
        return true
    end
    if self.toc_visible and self.toc_menu then
        local layout = self.toc_menu.layout
        local sel = self.toc_menu.selected
        if layout and sel and sel.y >= #layout then
            return self:focusBottomButton(1)
        end
        return self.toc_menu:onFocusMove({ 0, 1 })
    end
    return self:focusBottomButton(1)
end

function BookPreviewWidget:onFocusLeft()
    if self._btn_focus_idx then
        return self:focusBottomButton(self._btn_focus_idx - 1)
    end
    if self.toc_visible and self.toc_menu then
        return self.toc_menu:onPrevPage()
    end
    self:goPrevChapter()
    return true
end

function BookPreviewWidget:onFocusRight()
    if self._btn_focus_idx then
        return self:focusBottomButton(self._btn_focus_idx + 1)
    end
    if self.toc_visible and self.toc_menu then
        return self.toc_menu:onNextPage()
    end
    self:goNextChapter()
    return true
end

function BookPreviewWidget:onFocusPress()
    if self._btn_focus_idx then
        local btn = self:getBottomButtons()[self._btn_focus_idx]
        if btn and btn.callback then
            btn.callback()
        end
        return true
    end
    if self.toc_visible and self.toc_menu then
        return self.toc_menu:onPress()
    end
    return self:onShowActionsMenu()
end

function BookPreviewWidget:onToggleToc()
    self:toggleToc()
    return true
end

function BookPreviewWidget:onAddToShelf()
    if H.is_func(self.on_add_to_shelf) then
        self.on_add_to_shelf()
    end
    return true
end

function BookPreviewWidget:onNextChapter()
    self:goNextChapter()
    return true
end

function BookPreviewWidget:onPrevChapter()
    self:goPrevChapter()
    return true
end

function BookPreviewWidget:onShowFullChapterTitle()
    if self.toc_visible and not self._btn_focus_idx and self.toc_menu then
        if self.toc_menu.sendHoldEventToFocusedWidget then
            return self.toc_menu:sendHoldEventToFocusedWidget()
        end
        return Menu.onRight(self.toc_menu)
    end
    return true
end

function BookPreviewWidget:onShowActionsMenu()
    local dialog
    local buttons = {
        {
            {
                text = self.toc_visible and "收起目录" or "展开目录",
                callback = function()
                    UIManager:close(dialog)
                    self:toggleToc()
                end,
            },
        },
        {
            {
                text = "上一章",
                callback = function()
                    UIManager:close(dialog)
                    self:goPrevChapter()
                end,
            },
            {
                text = "下一章",
                callback = function()
                    UIManager:close(dialog)
                    self:goNextChapter()
                end,
            },
        },
    }
    if H.is_func(self.on_add_to_shelf) then
        table.insert(buttons, {{
            text = self.action_text or "加入书架",
            callback = function()
                UIManager:close(dialog)
                self.on_add_to_shelf()
            end,
        }})
    end
    dialog = ButtonDialog:new{ buttons = buttons }
    UIManager:show(dialog)
    return true
end

function BookPreviewWidget:loadChapterAt(pos)
    local chapter = self.chapters and self.chapters[pos]
    if not chapter or chapter.isVolume then return end

    self.current_pos = pos
    self._load_seq = self._load_seq + 1
    local seq = self._load_seq

    local title_text = string.format("%s · %s", self.bookinfo.name or "预览", chapter.title or "")
    self.title_bar:setTitle(title_text, true)
    self:syncTocToCurrentChapter()
    self:rebuildLayout("正在加载正文...")

    local request_chapter = {
        url = chapter.url,
        chapterUrl = chapter.chapterUrl,
        bookUrl = chapter.bookUrl or self.bookinfo.bookUrl,
        origin = chapter.origin or self.bookinfo.origin,
        title = chapter.title,
        index = chapter.index,
        chapters_index = chapter.chapters_index,
        name = self.bookinfo.name,
        variable = chapter.variable,
        bookVariable = chapter.bookVariable or self.bookinfo.variable,
        isVip = chapter.isVip,
        isPay = chapter.isPay,
    }
    local next_pos = find_adjacent_chapter_pos(self.chapters, pos, 1)
    if next_pos and self.chapters[next_pos].chapterUrl then
        request_chapter.nextChapterUrl = self.chapters[next_pos].chapterUrl
    end

    if self._active_load and self._active_load.cancel then
        pcall(self._active_load.cancel, self._active_load, "superseded")
        self._active_load = nil
    end

    self._active_load = Backend.async:pGetChapterContent(request_chapter):run(function(ok, response)
        if seq ~= self._load_seq then return end
        self._active_load = nil
        if not ok then
            if response == "cancelled" or response == "superseded" then return end
            self:rebuildLayout("获取正文失败: " .. tostring(response or "未知错误"))
            return
        end
        Backend:HandleResponse(response, function(content)
            if seq ~= self._load_seq then return end
            self:rebuildLayout(format_preview_content(content, self.bookinfo))
        end, function(err_msg)
            if seq ~= self._load_seq then return end
            self:rebuildLayout("获取正文失败: " .. tostring(err_msg or "未知错误"))
        end)
    end)
end

function BookPreviewWidget:onClosePreview()
    if self.toc_visible then
        return self:focusBottomButton(1)
    end
    return self:onClose()
end

function BookPreviewWidget:onClose()
    UIManager:close(self)
    return true
end

function BookPreviewWidget:onCloseWidget()
    self._load_seq = self._load_seq + 1
    if self._active_load and self._active_load.cancel then
        pcall(self._active_load.cancel, self._active_load, "closed")
        self._active_load = nil
    end
    if self.scroll_text and self.scroll_text.free then
        pcall(self.scroll_text.free, self.scroll_text)
        self.scroll_text = nil
    end
    if H.is_func(self.on_cleanup) then
        pcall(self.on_cleanup)
    end
end

local BookPreview = {}

function BookPreview.open(bookinfo, opts)
    if not (H.is_tbl(bookinfo) and H.is_str(bookinfo.bookUrl) and bookinfo.bookUrl ~= "") then
        return MessageBox:error("书籍信息不完整，无法预览")
    end
    opts = opts or {}

    local session = { temp_saved = false, promoted = false, cleaned = false }
    local function cleanup_remote()
        if session.temp_saved and not session.promoted and not session.cleaned then
            session.cleaned = true
            pcall(function() Backend.apiClient:deleteBook(bookinfo) end)
        end
    end

    local preview_widget = nil
    local on_add = nil
    if H.is_func(opts.on_add_to_shelf) then
        on_add = function()
            opts.on_add_to_shelf(function()
                session.promoted = true
                if preview_widget then
                    preview_widget:onClose()
                    preview_widget = nil
                end
            end)
        end
    end

    local function open_preview_chapters(chapters, temp_saved)
        if not H.is_tbl(chapters) or #chapters == 0 then
            return MessageBox:notice("未获取到章节目录")
        end
        session.temp_saved = temp_saved == true
        preview_widget = BookPreviewWidget:new{
            bookinfo = bookinfo,
            chapters = chapters,
            action_text = opts.action_text or "加入书架",
            on_add_to_shelf = on_add,
            on_cleanup = cleanup_remote,
        }
        UIManager:show(preview_widget)
    end

    local need_remote_session = needs_remote_temp_session(bookinfo)
    if not need_remote_session then
        return Backend.async:getChaptersList(bookinfo):loading("正在加载预览目录...", function(proc_ok, resp)
            if not proc_ok then
                if resp == "cancelled" then return end
                return MessageBox:error("获取预览目录失败: " .. tostring(resp or "子进程异常"))
            end
            if not (H.is_tbl(resp) and resp.type == "SUCCESS") then
                return MessageBox:error("获取预览目录失败: " .. tostring((resp and resp.message) or "获取目录失败"))
            end
            open_preview_chapters(normalize_chapters(resp.body, bookinfo), false)
        end, { timeout = 25, silent_cancel = true })
    end

    TaskProg.loading({
        text = "正在加载预览目录...",
        async = true,
        runnable = function()
            local saved = false
            local save_ok, save_err = Backend.apiClient:saveBook(bookinfo)
            if not save_ok then
                return { ok = false, err = tostring(save_err or "远端临时保存失败") }
            end
            saved = true

            local resp = Backend:getChaptersList(bookinfo)
            if not (H.is_tbl(resp) and resp.type == "SUCCESS") then
                pcall(function() Backend.apiClient:deleteBook(bookinfo) end)
                return { ok = false, err = tostring((resp and resp.message) or "获取目录失败") }
            end

            local chapters = normalize_chapters(resp.body, bookinfo)
            if #chapters == 0 then
                pcall(function() Backend.apiClient:deleteBook(bookinfo) end)
                return { ok = true, chapters = {}, temp_saved = false }
            end
            return { ok = true, chapters = chapters, temp_saved = saved }
        end,
        callback = function(proc_ok, res)
            if not proc_ok then
                if res == "cancelled" then return end
                return MessageBox:error("获取预览目录失败: " .. tostring(res or "子进程异常"))
            end
            if not H.is_tbl(res) then
                return MessageBox:error("获取预览目录失败: 返回数据异常")
            end
            if not res.ok then
                return MessageBox:error("获取预览目录失败: " .. tostring(res.err or "未知错误"))
            end
            open_preview_chapters(res.chapters, res.temp_saved)
        end,
        timeout = 25,
        silent_cancel = true,
    })
end

return BookPreview
