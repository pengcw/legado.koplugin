local util = require("util")
local UIManager = require("ui/uimanager")
local Backend = require("Legado/Backend")
local MessageBox = require("Legado/MessageBox")
local LocalExtension = require("Legado.LocalExtension")
local PlgState = require("Legado/PlgState")
local TaskProg = require("Legado.task.Progress")
local H = require("Legado/Helper")
local FS = require("Legado.Helper.FS")
local Probe = require("Legado.Helper.Probe")
local Error = require("Legado.Helper.Error")

local layout_labels = { list = "文字列表", cover = "封面列表", grid = "封面网格" }
local M = {}

function M.toggleSyncReading(settings)
    settings = H.is_tbl(settings) and settings or Backend:getSettings()
    local ok_msg = settings.sync_reading and "关闭" or "开启"
    settings.sync_reading = not settings.sync_reading or nil
    Backend:HandleResponse(Backend:saveSettings(settings), function()
        MessageBox:info(string.format("设置已%s", ok_msg))
    end, function(err_msg)
        MessageBox:error('设置失败:', err_msg)
    end)
    return settings
end

local function get_engine_version()
    local status = LocalExtension.status(true)
    return status.usable and tostring(status.version) or "不可用"
end

local function check_local_engine(menu_def)
    local ok, status = pcall(LocalExtension.status, true)
    if not ok then
        return MessageBox:error("检查扩展状态失败：" .. Error.extract_message(status))
    end
    if status.usable then
        return MessageBox:notice("扩展已可正常使用。")
    end

    local confirm_text
    if not status.any_file then
        confirm_text = "未找到扩展文件（Legado/spore/local/），是否现在安装？"
    elseif not status.loadable then
        confirm_text = "扩展无法加载，是否下载并修复？"
    elseif status.abi_ok == false then
        confirm_text = "扩展接口异常，是否下载并修复？"
    else
        confirm_text = "扩展与当前插件不兼容，是否更新？"
    end

    MessageBox:confirm(confirm_text, function(confirmed)
        if not confirmed then return end
        Backend:shutdownLocalWorker("extension_changed")
        local Update = require("Legado/Update")
        Update:ensureEngineLibrary(function()
            MessageBox:notice("扩展已修复，版本：v" .. get_engine_version())
            if menu_def and menu_def.updateItems then menu_def:updateItems() end
        end, function(err_msg, shown_in_progress)
            if shown_in_progress or err_msg == "已取消安装" then return end
            local message = Error.extract_message(err_msg or "未知错误")
            Probe.fail("Update", "安装解析扩展", "", nil, message)
            MessageBox:error(Error.format_failure("扩展修复失败", message))
        end, true)
    end, { ok_text = "修复", cancel_text = "取消" })
end

local function refresh_reader_style(ui, expected_doc)
    if not ui then
        local ok, ReaderUI = pcall(require, "apps/reader/readerui")
        ui = ok and ReaderUI and ReaderUI.instance
    end
    if not (ui and ui.document and ui.styletweak) then return end
    if expected_doc and ui.document ~= expected_doc then return end
    local Env = require("Legado.Helper.Env")
    if Env.is_legado_chapter_cache(nil, ui) or Env.is_legado_skeleton_book(nil, ui) then
        ui.styletweak:updateCssText(true)
    end
end

function M.previewCustomStyle()
    local EpubHelper = require("Legado/EpubHelper")
    local path = EpubHelper.getUserCssPath()
    if not util.fileExists(path) then
        local ok, err = EpubHelper.refreshStyles()
        if not ok or not util.fileExists(path) then
            return MessageBox:error("自定义样式文件创建失败：" .. tostring(err or path))
        end
    end
    local css, err = util.readFromFile(path, "rb")
    if not css then
        return MessageBox:error("自定义样式文件读取失败：" .. tostring(err or path))
    end

    local TextViewer = require("ui/widget/textviewer")
    local viewer
    viewer = TextViewer:new{
        title = "Legado 自定义样式",
        text = "默认段评样式会自动应用，无需修改此文件。\n"
            .. "要应用自定义 CSS，请在阅读页启用：样式微调 → 用户样式微调 → Legado 自定义。"
            .. "点按用于本书；长按可设为所有书籍的默认样式。\n\n"
            .. css,
        text_type = "code",
        para_direction_rtl = false,
        auto_para_direction = false,
        buttons_table = {{
            { text = "关闭", callback = function() UIManager:close(viewer) end },
            { text = "编辑 CSS", callback = function()
                local editor = require("pluginloader"):getPluginInstance("texteditor")
                if not editor then
                    return MessageBox:info("请先启用“文本编辑器”：\n顶部菜单 → 插件管理 → 文本编辑器。")
                end
                UIManager:close(viewer)
                local ui = editor.ui
                local document = ui and ui.document
                editor:openFile(path, function()
                    if document then refresh_reader_style(ui, document) end
                end)
            end },
        }},
    }
    UIManager:show(viewer)
end

local function local_extension_item()
    local sub_item_table = {
                {
                    text = "关于扩展",
                    keep_menu_open = true,
                    callback = function()
                        local ok, status = pcall(LocalExtension.status, true)
                        if not ok then
                            return MessageBox:error("检查扩展状态失败：" .. Error.extract_message(status))
                        end
                        if status.usable then
                            return MessageBox:info("本扩展针对资源有限的设备优化。服务端暂不可用时，可在本机解析书源。\n\n安卓阅读：浏览书源的「发现」内容。\nReader3：按已同步的替换规则净化文本。\n\n当前版本：v" .. tostring(status.version))
                        end
                        if not status.any_file then
                            return MessageBox:error("未找到扩展文件（Legado/spore/local/），请修复。")
                        elseif not status.loadable then
                            return MessageBox:error("扩展无法加载，请修复。")
                        elseif status.abi_ok == false then
                            return MessageBox:error("扩展接口异常，请修复。")
                        end
                        return MessageBox:error("扩展与当前插件不兼容，请修复。")
                    end,
                }, {
                    text = "检查/修复扩展",
                    keep_menu_open = true,
                    callback = function(menu_def)
                        check_local_engine(menu_def)
                    end,
                }, {
                    text = "书源设置",
                    callback = function()
                        require("Legado/BookSourceResults"):openLocalBookSourceSettings()
                    end,
                }, {
                    text = "替换净化",
                    callback = function()
                        LocalExtension.showReplaceRules()
                    end,
                }, {
                    text = "停用本地解析",
                    callback = function(menu_def)
                        MessageBox:confirm("停用本地解析并切换为云端模式？", function(confirmed)
                            if not confirmed then return end
                            local ok, err_msg = Backend:toggleLocalMode(false)
                            if not ok then
                                return MessageBox:error("停用本地解析失败: " .. tostring(err_msg or "未知错误"))
                            end
                            MessageBox:notice("已停用本地解析")
                            if menu_def and menu_def.updateItems then menu_def:updateItems() end
                        end, { ok_text = "停用", cancel_text = "取消" })
                    end,
                }, {
                    text = "清除扩展库",
                    keep_menu_open = true,
                    callback = function(menu_def)
                        MessageBox:confirm("确定清除解析扩展库？\n清除后将恢复使用云端接口", function(confirmed)
                            if not confirmed then return end
                            if Backend:_isLocal() then
                                local ok, err_msg = Backend:toggleLocalMode(false)
                                if not ok then
                                    return MessageBox:error("停用本地解析失败: " .. tostring(err_msg or "未知错误"))
                                end
                            end
                            Backend:shutdownLocalWorker("extension_removed")
                            local ok, err_msg = LocalExtension.remove()
                            if not ok then
                                return MessageBox:error("卸载扩展库失败: " .. tostring(err_msg or "未知错误"))
                            end
                            MessageBox:notice("解析扩展库已卸载")
                            if menu_def and menu_def.updateItems then menu_def:updateItems() end
                        end, { ok_text = "卸载", cancel_text = "取消" })
                    end,
                },
        }
        if not Backend:_isLocal() then
            for index, item in ipairs(sub_item_table) do
                if item.text == "停用本地解析" then
                    table.remove(sub_item_table, index)
                    break
                end
            end
        end
        return { text = "本地解析", sub_item_table = sub_item_table }
end

function M.getItems()
    local function update_settings_menu(menu_def)
        if menu_def and menu_def.updateItems then menu_def:updateItems() end
    end

    local function reading_mode_item()
        local function save_reading_mode(chapter_mode, menu_def)
            local settings = Backend:getSettings()
            if (settings.chapter_mode ~= false) == chapter_mode then return end

            local function save()
                settings.chapter_mode = chapter_mode
                Backend:HandleResponse(Backend:saveSettings(settings), function()
                    PlgState:clearReadingRoute()
                    if chapter_mode then
                        MessageBox:notice("已切换为分章阅读")
                    end
                    if menu_def and menu_def.updateItems then menu_def:updateItems() end
                end, function(err_msg)
                    MessageBox:error("设置失败：", tostring(err_msg))
                end)
            end

            if chapter_mode then
                save()
            else
                MessageBox:confirm(
                    "整本阅读会边看边注入章节，提供与本地书籍一致的整体阅读体验，集中记录阅读历史与统计笔记，无需预先下载全书。此功能测试阶段，遇到问题可切回分章阅读。",
                    function(confirmed)
                        if confirmed then save() end
                    end,
                    { ok_text = "继续切换", cancel_text = "取消" }
                )
            end
        end

        return {
            text_func = function()
                local chapter_mode = Backend:getSettings().chapter_mode ~= false
                local mode_name = chapter_mode and "分章" or "整本"
                return "阅读方式:" .. mode_name
            end,
            _legado_reading_mode = true,
            help_text = "选择分章阅读，或在同一本书中按需注入章节的整本阅读。",
            sub_item_table_func = function()
                local items = {
                    {
                        text = "分章阅读",
                        checked_func = function()
                            return Backend:getSettings().chapter_mode ~= false
                        end,
                        callback = function(menu_def)
                            save_reading_mode(true, menu_def)
                        end,
                    }, {
                        text = "整本阅读",
                        help_text = "边看边将章节注入同一本书，无需预先下载全书，提供与本地书籍一致的整体阅读体验，让阅读历史、阅读统计等信息集中记录。",
                        checked_func = function()
                            return Backend:getSettings().chapter_mode == false
                        end,
                        callback = function(menu_def)
                            save_reading_mode(false, menu_def)
                        end,
                    },
                }
                return items
            end,
        }
    end

    local virtual_bookshelf_item = {
        text = "目录书架",
        sub_item_table = {
            {
                text = "启用",
                checked_func = function()
                    return Backend:getSettings().virtual_bookshelf_enabled == true
                end,
                callback = function(menu_def)
                    local settings = Backend:getSettings()
                    local enabled = settings.virtual_bookshelf_enabled ~= true
                    local dir = settings.virtual_bookshelf_dir
                    if enabled and not (H.is_str(dir) and dir ~= "" and util.directoryExists(dir)) then
                        return MessageBox:info("请先设置目标目录")
                    end
                    local updated = util.tableDeepCopy(settings)
                    updated.virtual_bookshelf_enabled = enabled
                    Backend:HandleResponse(Backend:saveSettings(updated), function()
                        update_settings_menu(menu_def)
                        if enabled then
                            MessageBox:notice("已开启，历史书籍可点「刷新目录」补建")
                        end
                    end, function(err)
                        MessageBox:error("设置失败：", tostring(err))
                    end)
                end,
            }, {
                text_func = function()
                    local dir = Backend:getSettings().virtual_bookshelf_dir
                    if not (H.is_str(dir) and dir ~= "") then return "目标目录：未设置" end
                    local name = require("ffi/util").basename(dir)
                    return "目标目录：" .. (name ~= "" and name or "/")
                end,
                hold_callback = function()
                    local dir = Backend:getSettings().virtual_bookshelf_dir
                    MessageBox:info("目标目录：" .. (H.is_str(dir) and dir ~= "" and dir or "未设置"))
                end,
                callback = function(menu_def)
                    local dir = Backend:getSettings().virtual_bookshelf_dir
                    local has_dir = H.is_str(dir) and dir ~= ""
                    local function open_dir_chooser()
                        local PathChooser = require("ui/widget/pathchooser")
                        UIManager:show(PathChooser:new{
                            title = "选择目标目录",
                            path = has_dir and dir or require("Legado.Helper.Env").getHomeDir(),
                            select_directory = true,
                            select_file = false,
                            onConfirm = function(chosen_dir)
                                if not (H.is_str(chosen_dir) and chosen_dir ~= "" and util.directoryExists(chosen_dir)) then
                                    return MessageBox:error("选择的目录不可用")
                                end
                                local settings = util.tableDeepCopy(Backend:getSettings())
                                local old_dir = settings.virtual_bookshelf_dir
                                settings.virtual_bookshelf_dir = chosen_dir
                                Backend:HandleResponse(Backend:saveSettings(settings), function()
                                    update_settings_menu(menu_def)
                                    local message = "目标目录已设置为：" .. chosen_dir
                                    if H.is_str(old_dir) and old_dir ~= "" and old_dir ~= chosen_dir then
                                        message = message .. "\n请按需手动清理原目录中的旧文件：" .. old_dir
                                    end
                                    MessageBox:notice(message)
                                end, function(err)
                                    MessageBox:error("设置失败：", tostring(err))
                                end)
                            end,
                        })
                    end
                    if not has_dir then
                        return open_dir_chooser()
                    end
                    local dialog
                    dialog = require("ui/widget/buttondialog"):new{
                        title = "目标目录：" .. dir
                            .. "\n清空后将关闭目录书架，已有文件不受影响。",
                        buttons = {
                            {{
                                text = "选择目录",
                                callback = function()
                                    UIManager:close(dialog)
                                    open_dir_chooser()
                                end,
                            }},
                            {{
                                text = "清空设置",
                                enabled = true,
                                callback = function()
                                    local settings = util.tableDeepCopy(Backend:getSettings())
                                    settings.virtual_bookshelf_dir = ""
                                    settings.virtual_bookshelf_enabled = false
                                    Backend:HandleResponse(Backend:saveSettings(settings), function()
                                        UIManager:close(dialog)
                                        update_settings_menu(menu_def)
                                        MessageBox:notice("目标目录已清空，目录书架已关闭")
                                    end, function(err)
                                        MessageBox:error("设置失败：", tostring(err))
                                    end)
                                end,
                            }},
                            {{
                                text = "取消",
                                callback = function() UIManager:close(dialog) end,
                            }},
                        },
                    }
                    UIManager:show(dialog)
                end,
            }, {
                text = "刷新目录",
                help_text = "补建或更新当前书架已缓存书籍的快捷入口，不下载正文或删除旧文件。",
                keep_menu_open = true,
                enabled_func = function()
                    local settings = Backend:getSettings()
                    local dir = settings.virtual_bookshelf_dir
                    return settings.virtual_bookshelf_enabled == true
                        and H.is_str(dir) and dir ~= "" and util.directoryExists(dir)
                end,
                callback = function()
                    UIManager:nextTick(function()
                        local result, err = require("Legado/BookEntry").mapCachedBooks(Backend)
                        if not result then return MessageBox:error(err) end
                        MessageBox:info(string.format("刷新完成：成功 %d 本，跳过 %d 本，失败 %d 本", result.mapped, result.skipped, result.failed))
                    end)
                end,
            }, {
                text = "说明",
                keep_menu_open = true,
                callback = function()
                    MessageBox:info([[为云端书籍生成占位映射，像本地书一样在文件管理器、Bookshelf、SimpleUI 等桌面中展示并直接打开。

· 开启后，后续阅读的书籍会自动加入目录。
· 历史书籍或更换目录后，可点击「刷新目录」补建。
· 关闭设置不会删除占位文件，可手动清理。]])
                end,
            },
        },
    }
    local progress_sync_item = {
        text = "进度同步",
        sub_item_table_func = function()
            local sync_items = {}
            if Backend:canSyncProgress() then
                sync_items[#sync_items + 1] = {
                    text = "自动上传进度",
                    help_text = "阅读时，自动上传阅读进度",
                    checked_func = function()
                        return Backend:getSettings().sync_reading == true
                    end,
                    callback = function()
                        M.toggleSyncReading(Backend:getSettings())
                    end,
                }
            end
            for _, item in ipairs(require("Legado/WebDavProgress").buildSettingsItems(update_settings_menu)) do
                sync_items[#sync_items + 1] = item
            end
            return sync_items
        end,
    }
    local layout_choices = {}
    for _, mode in ipairs({ "list", "cover", "grid" }) do
        layout_choices[#layout_choices + 1] = {
            text = layout_labels[mode],
            checked_func = function() return Backend:getSettings().shelf_layout == mode end,
            callback = function(menu_def)
                local settings = util.tableDeepCopy(Backend:getSettings())
                settings.shelf_layout = mode
                Backend:HandleResponse(Backend:saveSettings(settings), function()
                    local library = require("Legado/LibraryView").instance
                    local shelf = library and library.book_shelf
                    if shelf and UIManager:isWidgetShown(shelf) then shelf:updateItems() end
                    update_settings_menu(menu_def)
                end, function(err) MessageBox:error("设置失败：", err) end)
            end,
        }
    end
    local items = {
    {
        text = "服务设置",
        callback = function()
            require("Legado/WebConfigDialog"):openWebConfigManager()
        end,
    }, virtual_bookshelf_item, {
        text = "界面设置",
        sub_item_table = {
            {
                text_func = function() return "书架布局：" .. layout_labels[Backend:getSettings().shelf_layout] end,
                sub_item_table = layout_choices,
            }, {
                text_func = function()
                    local settings = Backend:getSettings()
                    local default_items = Backend:getDefaultShelfListPageSize({ shelf_layout = "list" })
                    local current = settings.items_per_page or default_items
                    return string.format("文字列表项数：%d", current)
                end,
                keep_menu_open = true,
                callback = function(menu_def)
                    local settings = Backend:getSettings()
                    local default_items = Backend:getDefaultShelfListPageSize({ shelf_layout = "list" })
                    local thread_spin = require("ui/widget/spinwidget"):new{
                        value = settings.items_per_page or default_items,
                        value_min = 4,
                        value_max = 15,
                        value_step = 1,
                        value_hold_step = 3,
                        ok_text = "确定",
                        title_text = "文字列表项数",
                        info_text = "设置书架与搜索发现文字列表每页显示数量",
                        default_value = default_items,
                        default_text = tostring(default_items),
                        callback = function(spin)
                            settings.items_per_page = spin.value
                            Backend:HandleResponse(Backend:saveSettings(settings), function()
                                MessageBox:notice(string.format("文字列表项数已设置为: %d", spin.value))
                                update_settings_menu(menu_def)
                            end, function(err_msg)
                                MessageBox:error("设置失败：", tostring(err_msg))
                            end)
                        end,
                    }
                    UIManager:show(thread_spin)
                end,
            }, {
                text_func = function()
                    local ratio = require("Legado/ChapterListing").getWidthRatio()
                    return string.format("阅读目录宽度：%.0f%%", ratio * 100)
                end,
                help_text = "设置阅读时目录宽度比例",
                keep_menu_open = true,
                callback = function(menu_def)
                    local listing = require("Legado/ChapterListing")
                    local ratio = listing.getWidthRatio()
                    local function save(value)
                        local settings = util.tableDeepCopy(Backend:getSettings())
                        settings.toc_width_ratio = value
                        Backend:HandleResponse(Backend:saveSettings(settings), function()
                            update_settings_menu(menu_def)
                            MessageBox:notice(value and string.format("已设置为：%.0f%%", value * 100) or "已恢复默认")
                        end, function(err) MessageBox:error("设置失败：", tostring(err)) end)
                    end
                    require("Legado/TocWidthPreview").show(ratio, listing.getDefaultWidthRatio(), save)
                end,
            }, {
                text = "搜索显示封面",
                checked_func = function() return Backend:getSettings().search_show_cover == true end,
                callback = function(menu_def)
                    local settings = util.tableDeepCopy(Backend:getSettings())
                    settings.search_show_cover = not (settings.search_show_cover == true)
                    Backend:HandleResponse(Backend:saveSettings(settings), function()
                        update_settings_menu(menu_def)
                    end, function(err) MessageBox:error("设置失败：", err) end)
                end,
            },
        },
    }, {
        text = "阅读设置",
        sub_item_table = {
            {
                text_func = function()
                    return string.format("预载章数: %d", Backend:getSettings().preload_chapters or 4)
                end,
                callback = function()
                    local settings = Backend:getSettings()
                    local thread_spin = require("ui/widget/spinwidget"):new{
                        value = settings.preload_chapters or 4,
                        value_min = 0,
                        value_max = 40,
                        value_step = 1,
                        value_hold_step = 5,
                        ok_text = "确定",
                        title_text = "预下载章节数",
                        info_text = "阅读时, 向后预缓存正文",
                        default_value = 4,
                        default_text = "4",
                        callback = function(spin)
                            settings.preload_chapters = spin.value
                            Backend:HandleResponse(Backend:saveSettings(settings), function()
                                MessageBox:notice(string.format("预缓存章节数已设置为: %d", spin.value))
                            end, function(err_msg)
                                MessageBox:error("设置失败：", tostring(err_msg))
                            end)
                        end,
                    }
                    UIManager:show(thread_spin)
                end,
            }, {
                text_func = function()
                    return string.format("下载并发数: %d", Backend:normalizeDownloadThreads(Backend:getSettings().download_threads))
                end,
                callback = function()
                    local settings = Backend:getSettings()
                    local thread_spin = require("ui/widget/spinwidget"):new{
                        value = Backend:normalizeDownloadThreads(settings.download_threads),
                        value_min = 1,
                        value_max = 6,
                        value_step = 1,
                        value_hold_step = 2,
                        ok_text = "确定",
                        title_text = "同时下载进程数",
                        info_text = "有的书源有限制\n（如正文异常，可尝试调为 1）",
                        default_value = 2,
                        default_text = "2",
                        callback = function(spin)
                            settings.download_threads = Backend:normalizeDownloadThreads(spin.value)
                            Backend:HandleResponse(Backend:saveSettings(settings), function()
                                MessageBox:notice(string.format("同时下载数已设置为: %d", spin.value))
                            end, function(err_msg)
                                MessageBox:error("设置失败：", tostring(err_msg))
                            end)
                        end,
                    }
                    UIManager:show(thread_spin)
                end,
            }, reading_mode_item(), progress_sync_item, {
                text = "书评设置",
                sub_item_table = {
                    {
                        text = "开启",
                        help_text = "显示段评、章评、神评和本章说。\n已有章节缓存需刷新；已生成的整本 EPUB 需用刷新后的章节重新生成。",
                        checked_func = function() return Backend:getSettings().show_book_reviews ~= false end,
                        callback = function(menu_def)
                            local settings = util.tableDeepCopy(Backend:getSettings())
                            settings.show_book_reviews = settings.show_book_reviews == false
                            Backend:HandleResponse(Backend:saveSettings(settings), function()
                                update_settings_menu(menu_def)
                                MessageBox:notice("设置已保存，已有章节需刷新后生效。")
                            end, function(err) MessageBox:error("设置失败：", err) end)
                        end,
                    }, {
                        text = "自定义样式",
                        help_text = "先预览，点“编辑 CSS”才打开文本编辑器。\n保存不会自动启用样式；请在用户样式微调中启用，可用于本书或所有书籍。",
                        callback = M.previewCustomStyle,
                    },
                },
            }, {
                text = "首字下沉",
                help_text = "章节首段首字放大下沉；取消勾选后对新旧缓存章节均立即生效。",
                checked_func = function()
                    return Backend:getSettings().enable_dropcaps ~= false
                end,
                callback = function(menu_def)
                    local settings = util.tableDeepCopy(Backend:getSettings())
                    settings.enable_dropcaps = (settings.enable_dropcaps == false)
                    Backend:HandleResponse(Backend:saveSettings(settings), function()
                        update_settings_menu(menu_def)
                        refresh_reader_style()
                    end, function(err_msg)
                        MessageBox:error("设置失败：", tostring(err_msg))
                    end)
                end,
            }, {
                text = "预读状态栏",
                help_text = "在底栏显示本书缓存状态：↓ 下载中，⏸ 暂停，↓ 0 空闲。",
                checked_func = function()
                    return Backend:getSettings().show_footer_task_status == true
                end,
                callback = function()
                    local settings = util.tableDeepCopy(Backend:getSettings())
                    settings.show_footer_task_status = (settings.show_footer_task_status ~= true)
                    Backend:HandleResponse(Backend:saveSettings(settings), function()
                        UIManager:broadcastEvent(require("ui/event"):new("RefreshAdditionalContent"))
                    end, function(err_msg)
                        MessageBox:error("设置失败：", tostring(err_msg))
                    end)
                end,
            },
        },
    },
    }
    return items
end

function M.getLocalExtensionItem()
    local engine_status = LocalExtension.status(true)
    if engine_status.any_file and engine_status.usable then
        return local_extension_item()
    end
end

return M
